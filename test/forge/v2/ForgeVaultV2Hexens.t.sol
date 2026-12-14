// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base, Days} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice One regression test per finding in Hexens' initial report of November 23, 2026 (PLYRA1-n), each failing
///         on the audited commit ebbb230.
contract ForgeVaultV2Hexens is ForgeV2Base {
    address internal erin = makeAddr("erin"); // second equity holder

    function _pool(uint16[3] memory a, uint32[3] memory r, uint16 feeBps, uint256 cap)
        internal
        returns (ForgeVaultV2 v)
    {
        ForgeFactoryV2.CreatePoolParams memory p = _params(a, r, 1 hours);
        p.capacity = cap;
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, feeBps, 60);
        f.setSealApproved(address(seal), true);
        v = ForgeVaultV2(f.createPool(p, _proofs(DAY0)));
        vm.stopPrank();
    }

    function _status() internal view returns (ForgeVaultV2.Status) {
        return vault.status();
    }

    function _coupon(uint256 lent, uint256 aprBps) internal pure returns (uint256) {
        return lent * aprBps * (uint256(30) * 10_000 / 365) / 1e8;
    }

    /// @dev 75,000 / 17,500 and two equity holders of 5,000 each, 100,000 drawn: equity's 7,500 share of the capital
    ///      out stays in, so 2,500 of its idle cash can leave.
    function _twoEquityHolders() internal {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 5_000e6);
        _deposit(erin, 2, 5_000e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
    }

    // ---------------------------------------------------------------- PLYRA1-4

    function test_PLYRA1_4_aHolderTakesOnlyTheirShareOfTheTranchesIdleCash() public {
        _twoEquityHolders();
        assertEq(vault.withdrawable(2), 2_500e6, "the tranche can release 2,500");
        assertEq(vault.maxWithdrawShares(2, carol), 1_250e6, "half the tranche's shares, half of what it can release");

        vm.prank(carol);
        vm.expectRevert();
        vault.withdraw(2, 1_250e6 + 1);

        vm.prank(carol);
        assertEq(vault.withdraw(2, 1_250e6), 1_250e6);
        assertEq(vault.maxWithdrawShares(2, carol), 0, "nothing more until the pool's cash or capital changes");
        assertEq(vault.maxWithdrawShares(2, erin), 1_250e6, "the other holder's share is still there");
        vm.prank(erin);
        assertEq(vault.withdraw(2, 1_250e6), 1_250e6);

        // A $2,500 loss now costs each of them the same.
        _submit(vault, _report(1, DAY1, 0, 2_500e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(vault.previewWithdraw(2, vault.sharesOf(2, carol)), vault.previewWithdraw(2, vault.sharesOf(2, erin)));
    }

    // ---------------------------------------------------------------- PLYRA1-5

    function test_PLYRA1_5_capitalReturnedAfterTheReportDayEarnsTheNextPeriodsCoupon() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6); // August 1
        _fund(originator, 10_000_000e6);

        // The August report (through August 31) is signed; the loans repay September 10 and the capital comes back
        // before the report is submitted.
        vm.warp(Days.start(20_260_910));
        vm.prank(originator);
        usd.approve(address(vault), type(uint256).max);
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        _submit(vault, _report(1, DAY1, _coupon(75_000e6, 600) + _coupon(17_500e6, 1100), 0, 0));
        assertEq(vault.peakDeployed(), 100_000e6, "the 100,000 was out from September 1 to 10");

        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.CouponsOwed.selector);
        vault.close();

        uint256 seniorBefore = vault.claimableYield(0, alice);
        uint256 mezzBefore = vault.claimableYield(1, bob);
        _submit(vault, _report(2, DAY2, 370e6 + _coupon(75_000e6, 600) + _coupon(17_500e6, 1100), 0, 0));
        assertEq(vault.claimableYield(0, alice) - seniorBefore, _coupon(75_000e6, 600), "senior's September coupon");
        assertEq(vault.claimableYield(1, bob) - mezzBefore, _coupon(17_500e6, 1100), "mezzanine's September coupon");
        assertEq(vault.peakDeployed(), 0);
        vm.prank(originator);
        vault.close();
    }

    // ---------------------------------------------------------------- PLYRA1-7

    function test_PLYRA1_7_aDefaultDoesNotLiftWhileMezzanineIsUnderItsAllocation() public {
        vault = _pool([uint16(5000), uint16(3000), uint16(2000)], apr, 0, CAPACITY);
        _deposit(alice, 0, 50_000e6);
        _deposit(bob, 1, 30_000e6);
        _deposit(carol, 2, 20_000e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        vm.prank(originator);
        usd.approve(address(vault), type(uint256).max);

        _submit(vault, _report(1, DAY1, 0, 15_000e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(uint8(_status()), uint8(ForgeVaultV2.Status.Defaulted));

        vm.prank(originator);
        vault.returnCapital(80_000e6);
        vm.prank(bob);
        vault.withdraw(1, 30_000e6); // the Defaulted rule lets mezzanine out behind senior's 50,000
        assertEq(vault.trancheNav(1), 0);

        _submit(vault, _report(2, DAY2, 0, 0, 15_000e6));
        assertEq(vault.writtenDown(2), 0, "every write-down is cleared");
        assertEq(uint8(_status()), uint8(ForgeVaultV2.Status.Defaulted), "mezzanine covers none of the 5,000 out");
    }

    // ---------------------------------------------------------------- PLYRA1-11

    function test_PLYRA1_11_aLossRealizedBeforeTheReportStaysWithTheTrancheThatLentTheCapital() public {
        _deposit(alice, 0, 80_000e6);
        _deposit(bob, 1, 20_000e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);

        _submit(vault, _report(1, DAY1, 1_000e6, 5_000e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();

        uint256 seniorBefore = vault.claimableYield(0, alice);
        uint256 mezzBefore = vault.claimableYield(1, bob);
        _submit(vault, _report(2, DAY2, 2_000e6, 0, 0));
        assertEq(vault.claimableYield(0, alice) - seniorBefore, _coupon(75_000e6, 600), "senior earns on what it lent");
        assertEq(vault.claimableYield(1, bob) - mezzBefore, _coupon(17_500e6, 1100), "mezzanine earns on what it lent");
    }

    /// @dev Hexens' re-test of PLYRA1-11 (Elen, November 30): a loss written off and then restored in the same
    ///      period counts once in the coupon base. An earlier write-down leaves equity under its share of the
    ///      97,500 out, so its base is the 5,000 it held when the period began and the rest falls to the tranches
    ///      over it. A recovery of this period's 1,000 loss before the report leaves every coupon as it is when the
    ///      loss is not recovered. Fails on 4cc622e, where the recovery raised equity's NAV while the 1,000 still
    ///      counted as written off, so equity's base took 1,000 of senior's and mezzanine's.
    function test_PLYRA1_11_aLossRestoredInItsOwnPeriodCountsOnceInTheCouponBase() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 2_500e6, 0));
        vm.warp(NOW + 1 hours);
        vault.realizeLoss();
        _submit(vault, _report(2, DAY2, 0, 1_000e6, 0));
        vm.warp(NOW + 2 hours);
        vault.realizeLoss();
        assertEq(vault.trancheNav(2), 4_000e6, "equity held 5,000 when the period began and lost 1,000 in it");

        uint256 seniorBefore = vault.claimableYield(0, alice);
        uint256 mezzBefore = vault.claimableYield(1, bob);
        uint256 seniorOwed = vault.couponArrears(0);
        uint256 mezzOwed = vault.couponArrears(1);
        uint256 snap = vm.snapshotState();

        _submit(vault, _report(3, DAY3, 5_000e6, 0, 0));
        uint256 seniorUnrecovered = vault.claimableYield(0, alice) - seniorBefore;
        uint256 mezzUnrecovered = vault.claimableYield(1, bob) - mezzBefore;
        vm.revertToState(snap);

        _submit(vault, _report(3, DAY3, 5_000e6, 0, 1_000e6));
        assertEq(vault.claimableYield(0, alice) - seniorBefore, seniorUnrecovered, "senior's coupon ignores the recovery");
        assertEq(vault.claimableYield(1, bob) - mezzBefore, mezzUnrecovered, "mezzanine's coupon ignores the recovery");
        assertEq(seniorUnrecovered, seniorOwed + _coupon(75_000e6, 600), "senior earns on the 75,000 it lent");
        assertEq(mezzUnrecovered, mezzOwed + _coupon(17_500e6, 1100), "mezzanine earns on the 17,500 it lent");
    }

    // ---------------------------------------------------------------- PLYRA1-15

    function test_PLYRA1_15_theOrderOfRealizeLossAndTheReportDoesNotDecideTheStatus() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 4_000e6, 0));
        vm.warp(block.timestamp + 1 hours);
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, 0, 0, 0);
        r.principal = 10_000e6;
        uint256 snap = vm.snapshotState();

        vault.realizeLoss();
        _submit(vault, r);
        ForgeVaultV2.Status lossFirst = _status();
        uint256 navFirst = vault.trancheNav(2);
        vm.revertToState(snap);

        _submit(vault, r);
        if (vault.status() == ForgeVaultV2.Status.Impaired) vault.realizeLoss();
        assertEq(uint8(_status()), uint8(lossFirst), "the same loss and report leave the same status");
        assertEq(vault.trancheNav(2), navFirst);
    }

    // ---------------------------------------------------------------- PLYRA1-9

    function test_PLYRA1_9_aVetoCannotLandOnALossTheGuardianNeverReviewed() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 1_000e6, 0)); // loss A, pending
        uint256 lossA = vault.lossId();
        _submit(vault, _report(2, DAY2, 0, 2_000e6, 0)); // loss B gathers behind it
        (, uint256 pendingAmount, uint64 executeAfter) = vault.pendingLoss();
        assertEq(pendingAmount, 1_000e6);

        vm.warp(executeAfter + 1);
        vault.realizeLoss(); // A is written down and B queued with a fresh timelock
        (, pendingAmount,) = vault.pendingLoss();
        assertEq(pendingAmount, 2_000e6);

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.StaleVeto.selector, lossA + 1));
        vault.vetoLoss(lossA);

        vm.prank(guardian);
        vault.vetoLoss(lossA + 1); // a veto that names B still works
    }

    // ---------------------------------------------------------------- PLYRA1-14

    function test_PLYRA1_14_aLeaverPaysTheirShareOfAGatheredLoss() public {
        _twoEquityHolders();
        _submit(vault, _report(1, DAY1, 0, 90e6, 0)); // under the 100 floor: gathers, no freeze
        assertEq(vault.gatheredLoss(), 90e6);
        assertEq(uint8(_status()), uint8(ForgeVaultV2.Status.Active));

        assertEq(vault.previewWithdraw(2, 1_000e6), 991e6, "a share is worth its NAV after the loss it would absorb");
        uint256 navBefore = vault.trancheNav(2);
        vm.prank(carol);
        assertEq(vault.withdraw(2, 1_000e6), 991e6);
        assertEq(vault.trancheNav(2), navBefore - 991e6, "the leaver's 9 of the loss stays to absorb it");
    }

    // ---------------------------------------------------------------- PLYRA1-6

    function test_PLYRA1_6_theFeeIsChargedOnlyOnIncomeThePoolCollects() public {
        vault = _pool(alloc, apr, 1000, CAPACITY);
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        vm.prank(carol);
        vault.withdraw(2, 7_500e6); // wiped-out equity leaves for nothing
        assertEq(vault.totalShares(2), 0);

        uint256 before = usd.balanceOf(originator);
        _submit(vault, _report(2, DAY2, 10_000e6, 0, 0));
        uint256 paid = before - usd.balanceOf(originator);
        uint256 fee = vault.feesAccrued();
        assertGt(fee, 0);
        assertApproxEqAbs(fee, paid / 10, 1, "the fee is a tenth of what came in");
    }

    // ---------------------------------------------------------------- PLYRA1-13

    function test_PLYRA1_13_equitysCashTooSmallToCreditStaysHeld() public {
        vault = _pool(alloc, apr, 0, 1e21);
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 5e18); // more shares than 1e18 per unit, so one unit credits nothing per share
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);

        _submit(vault, _report(1, DAY1, 0, 1_000e6, 0)); // pending
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, 0, 0, 0);
        uint256 snap = vm.snapshotState();
        _submit(vault, r);
        uint256 coupons = vault.couponArrears(0) + vault.couponArrears(1);
        vm.revertToState(snap);
        r.interest = coupons + 1_000e6 + 1; // equity's cash held while the loss is pending: its write-down and a unit
        _submit(vault, r);
        assertEq(vault.residualHeld(), 1_000e6 + 1);

        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        uint256 accounted = vault.idleCash() + vault.yieldReserved() + vault.feesAccrued() + vault.residualHeld();
        assertEq(usd.balanceOf(address(vault)), accounted, "no unit is left in the pool without a bucket");
    }
}
