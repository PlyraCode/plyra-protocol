// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice Variant of the reported cross-tranche window problem (finding 3) with a different trigger: the default
///         lifts while senior is under its allocation, because _liftDefault checks only mezzanine and equity.
///         In Defaulted a senior holder who cannot withdraw (blocked, or simply not yet) has their share of idle
///         cash reserved; once the pool is Active again, mezzanine's "above its allocation" exceeds the idle cash
///         and mezzanine takes it.
contract ExitHuntSeniorShortfall is ForgeV2Base {
    address internal ann = makeAddr("ann"); // senior holder who does not withdraw during the default

    function setUp() public override {
        super.setUp();
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 1 days); // DeployLocal settings
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 days), _proofs(DAY0)));
        vm.stopPrank();
    }

    function test_aDefaultLiftedWithSeniorShortReleasesNoMoreThanTheCash() public {
        _deposit(ann, 0, 37_500e6);
        _deposit(dave, 0, 37_500e6);
        _deposit(bob, 1, 30_000e6); // 12,500 above mezzanine's allocation of the 100,000 out
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);

        // A 4,000 loss leaves equity at 3,500, under half its 7,200 allocation of the 96,000 out: Defaulted.
        _submit(vault, _report(1, DAY1, 0, 4_000e6, 0));
        vm.warp(block.timestamp + 1 days);
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.idleCash(), 12_500e6);

        // In Defaulted senior comes first: each senior holder can take a sixth of their shares.
        uint256 daveMax = vault.maxWithdrawShares(0, dave);
        vm.prank(dave);
        vault.withdraw(0, daveMax);
        assertApproxEqAbs(vault.idleCash(), 6_250e6, 1, "ann's share of the idle cash is what is left");
        assertEq(vault.withdrawable(1), 0, "reserved for ann: mezzanine waits behind senior's NAV");

        // The recovery restores equity and the default lifts, with senior under its allocation.
        _submit(vault, _report(2, DAY2, 0, 0, 4_000e6));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        uint256 seniorShare = vault.deployed() * 7500 / 10_000;
        assertLt(vault.trancheNav(0), seniorShare, "senior is short of its allocation of the capital out");
        assertApproxEqAbs(vault.idleCash(), 10_250e6, 1);
        assertEq(vault.withdrawable(0), 0, "ann cannot take anything");
        uint256 sum = vault.withdrawable(0) + vault.withdrawable(1) + vault.withdrawable(2);
        assertLe(sum, vault.idleCash(), "the tranches never release more than the cash");

        // Mezzanine takes all it can; equity's window is still there after.
        uint256 bobMax = vault.maxWithdrawShares(1, bob);
        uint256 carolMaxBefore = vault.maxWithdrawShares(2, carol);
        vm.prank(bob);
        vault.withdraw(1, bobMax);
        assertEq(vault.maxWithdrawShares(2, carol), carolMaxBefore, "equity keeps its window");
        if (carolMaxBefore != 0) {
            vm.prank(carol);
            vault.withdraw(2, carolMaxBefore);
        }

        // A later loss now reaches ann's senior NAV sooner: mezzanine's cushion left as cash.
        emit log_named_uint("mezz NAV left as cushion", vault.trancheNav(1));
        emit log_named_uint("ann still holds (all of it out)", vault.previewWithdraw(0, vault.sharesOf(0, ann)));
    }
}
