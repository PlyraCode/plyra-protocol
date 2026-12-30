// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice Immunefi 108793: when a report's own recovery ends the pending loss, equity's held cash pays that report's
///         senior and mezzanine coupons before any of it reaches equity.
///         A 1,000,000 pool, 750,000 / 175,000 / 75,000, 6% and 11%, fee 0, 1-day timelock.
contract HeldCashAfterCoupons is ForgeV2Base {
    uint256 private constant COUPONS = 5_274_925_000; // one 30-day period on 1,000,000

    function setUp() public override {
        super.setUp();
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 1 days);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 days), _proofs(DAY0)));
        vm.stopPrank();
        _deposit(alice, 0, 750_000e6);
        _deposit(bob, 1, 175_000e6);
        _deposit(carol, 2, 75_000e6);
        _fund(originator, 10_000_000e6);
        vm.prank(originator);
        vault.drawdown(1_000_000e6);
    }

    function _arrears() private view returns (uint256) {
        return vault.couponArrears(0) + vault.couponArrears(1);
    }

    function _past() private {
        (,, uint64 at) = vault.pendingLoss();
        vm.warp(at);
    }

    /// The recovery in full gives what the same recovery one unit short gives when the loss then ends on its own.
    function test_aRecoveryThatEndsTheLossLeavesTheCouponsPaid() public {
        _submit(vault, _report(1, DAY1, 20_000e6, 2_000e6, 0));
        uint256 held = vault.residualHeld();
        uint256 snap = vm.snapshotState();

        _submit(vault, _report(2, DAY2, 0, 0, 2_000e6));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(_arrears(), 0, "the held cash paid this report's coupons");
        assertEq(vault.residualHeld(), 0);
        uint256 equity = vault.claimableYield(2, carol);
        assertApproxEqAbs(equity, held - COUPONS, 5);
        vm.revertToState(snap);

        _submit(vault, _report(2, DAY2, 0, 0, 2_000e6 - 1));
        _past();
        vault.realizeLoss();
        assertEq(_arrears(), 0);
        assertApproxEqAbs(vault.claimableYield(2, carol), equity, 5, "one unit less changes one unit");
    }

    /// Held cash too small for the coupons goes to senior first, and what is short stays owed.
    function test_heldCashShortOfTheCouponsPaysSeniorFirst() public {
        _submit(vault, _report(1, DAY1, COUPONS + 1_000e6, 2_000e6, 0));
        uint256 held = vault.residualHeld();
        uint256 senior = vault.claimableYield(0, alice);
        _submit(vault, _report(2, DAY2, 0, 0, 2_000e6));
        assertEq(vault.claimableYield(2, carol), 0);
        assertApproxEqAbs(vault.claimableYield(0, alice) - senior, held, 5);
        assertApproxEqAbs(_arrears(), COUPONS - held, 5);
    }

    /// A report past the first timelock realizes that loss, queues the one behind it and recovers it in full.
    function test_aRecoveryOfTheLossBehindARealizedOneLeavesTheCouponsPaid() public {
        _submit(vault, _report(1, DAY1, 20_000e6, 2_000e6, 0));
        _submit(vault, _report(2, DAY2, COUPONS + 1_000e6, 3_000e6, 0));
        _past();
        _submit(vault, _report(3, DAY3, 0, 0, 3_000e6));
        (, uint256 pending,) = vault.pendingLoss();
        assertEq(pending, 0);
        assertEq(_arrears(), 0);
        assertEq(vault.residualHeld(), 0);
        assertGt(vault.claimableYield(2, carol), 0);
    }

    /// A pool is lifted out of default only by the held cash the coupons leave.
    function test_heldCashTheCouponsNeedDoesNotLiftADefault() public {
        _submit(vault, _report(1, DAY1, COUPONS, 75_000e6, 0));
        _past();
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        // Wiped-out equity leaves all but a share, so its write-down claim ends and only a rebuild can lift the pool.
        vm.prank(carol);
        vault.withdraw(2, 75_000e6 - 1);
        // About 70,000 is held: over equity's 69,225 allocation of 923,000 before the coupons, under it after them.
        _submit(vault, _report(2, DAY2, COUPONS + 70_000e6, 2_000e6, 0));
        assertGt(vault.residualHeld(), 69_225e6);
        assertLt(vault.residualHeld(), 69_225e6 + COUPONS / 2);
        uint256 snap = vm.snapshotState();
        _submit(vault, _report(3, DAY3, 0, 0, 2_000e6));
        uint8 inFull = uint8(vault.status());
        uint256 nav = vault.trancheNav(2);
        uint256 owed = _arrears();
        vm.revertToState(snap);
        _submit(vault, _report(3, DAY3, 0, 0, 2_000e6 - 1));
        _past();
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(inFull, uint8(vault.status()), "the last unit of a recovery does not choose the status");
        assertApproxEqAbs(nav, vault.trancheNav(2), 5);
        assertApproxEqAbs(owed, _arrears(), 5);
    }

    /// TRUST.md, report submitter: once a timelock has passed the loss ends first, with or without realizeLoss before
    /// the report. Holding the cash back only inside the report would hand the choice to whoever calls first.
    function test_pastTheTimelockTheHeldCashIsReleasedFirstEitherWay() public {
        _submit(vault, _report(1, DAY1, 20_000e6, 2_000e6, 0));
        _past();
        uint256 snap = vm.snapshotState();
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        uint256 inReport = vault.claimableYield(2, carol);
        uint256 owed = _arrears();
        vm.revertToState(snap);
        vault.realizeLoss();
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        assertEq(vault.claimableYield(2, carol), inReport);
        assertEq(_arrears(), owed);
        assertGt(owed, 0, "the coupon stays owed and later income pays it");
    }
}
