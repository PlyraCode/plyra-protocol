// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice Regressions for bug bounty reports on the vault.
contract ForgeVaultV2BountyTest is ForgeV2Base {
    /// @dev A sub-floor loss gathers; capital comes back down to it; equity's only holder tries to leave in full.
    function _equityAloneOverASubFloorLoss() internal {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(10_000e6);
        _fund(originator, 10_000_000e6);
        vm.prank(originator);
        usd.approve(address(vault), type(uint256).max);
        _submit(vault, _report(1, DAY1, 0, 5e6, 0)); // 5 dollars on 10,000 out, under the 10 bps floor
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        uint256 back = vault.deployed() - vault.gatheredLoss();
        vm.prank(originator);
        vault.returnCapital(back);
    }

    function test_theLastShareCannotLeaveALossShareWithNoOne() public {
        _equityAloneOverASubFloorLoss();
        uint256 all = vault.totalShares(2);
        vm.prank(carol);
        vm.expectRevert(ForgeVaultV2.LastShareCarriesLoss.selector);
        vault.withdraw(2, all);

        uint256 max = vault.maxWithdrawShares(2, carol);
        assertEq(max, all - 1, "everything but the last share");
        vm.prank(carol);
        vault.withdraw(2, max);

        // The loss is recovered: the cash it held back reaches the share still holding it.
        _submit(vault, _report(2, DAY2, 0, 0, 5e6));
        assertEq(vault.gatheredLoss(), 0);
        uint256 last = vault.sharesOf(2, carol);
        assertEq(last, 1);
        uint256 before = usd.balanceOf(carol);
        vm.prank(carol);
        vault.withdraw(2, last);
        assertEq(vault.totalShares(2), 0);
        assertEq(vault.trancheNav(2), 0, "no NAV left without shares");
        assertGe(usd.balanceOf(carol) - before, 5e6, "the recovered cash went to its holder");
    }

    /// @dev Immunefi 108664: after a realized loss leaves equity short of its allocation but the pool Active, the
    ///      tranches together could release more than the idle cash, so a holder in two tranches took another
    ///      senior holder's exit window.
    function test_theTranchesNeverReleaseMoreThanTheIdleCash() public {
        ForgeFactoryV2.CreatePoolParams memory p = _params([uint16(5000), uint16(3000), uint16(2000)], apr, 1 hours);
        p.capacity = 1_000_000e6;
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 60);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(p, _proofs(DAY0)));
        vm.stopPrank();
        address a = makeAddr("a"); // half of senior and all of mezzanine
        address b = makeAddr("b"); // the other half of senior
        _deposit(a, 0, 250_000e6);
        _deposit(b, 0, 250_000e6);
        _deposit(a, 1, 300_000e6);
        _deposit(carol, 2, 180_000e6);
        vm.prank(originator);
        vault.drawdown(900_000e6);
        _submit(vault, _report(1, DAY1, 0, 89_000e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertLe(
            vault.withdrawable(0) + vault.withdrawable(1) + vault.withdrawable(2), vault.idleCash(), "no more than the cash"
        );

        uint256 aSenior = vault.maxWithdrawShares(0, a);
        vm.prank(a);
        vault.withdraw(0, aSenior);
        uint256 aMezz = vault.maxWithdrawShares(1, a);
        if (aMezz != 0) {
            vm.prank(a);
            vault.withdraw(1, aMezz);
        }
        assertEq(vault.maxWithdrawShares(0, b), aSenior, "b keeps the same window as a");
        vm.prank(b);
        vault.withdraw(0, aSenior);
    }
}
