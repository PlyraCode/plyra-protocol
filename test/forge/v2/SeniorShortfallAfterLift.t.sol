// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice Regression: in Defaulted senior can leave below its allocation of the capital out, and the default lifts
///         without checking senior. On the audited code the Active limits then summed above the idle cash, so a holder
///         of mezzanine and equity could drain another mezzanine holder's exit window. Closed by the withdrawable() fix
///         for Immunefi 108664, which locks the capital that falls on each tranche when another is short.
contract SeniorShortfallAfterLift is ForgeV2Base {
    address internal mallory = makeAddr("mallory"); // mezzanine and all of equity

    /// @dev DeployLocal's settings: 0 fee, one-day minimum loss timelock.
    function _prodPool() internal returns (ForgeVaultV2 v) {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 1 days);
        f.setSealApproved(address(seal), true);
        v = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 days), _proofs(DAY0)));
        vm.stopPrank();
    }

    function _share(uint8 t) internal view returns (uint256) {
        return (vault.deployed() * vault.allocationBps(t) + 9_999) / 10_000;
    }

    /// @dev 75,000 / 17,500 / 7,500, all drawn; 50,000 comes back; a 7,500 loss wipes equity and defaults the pool;
    ///      senior takes the 50,000 idle under the Defaulted rule; a 7,500 recovery restores equity and lifts it.
    function _setUpLiftedPool() internal {
        vault = _prodPool();
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 8_750e6);
        _deposit(mallory, 1, 8_750e6);
        _deposit(mallory, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        vm.prank(originator);
        usd.approve(address(vault), type(uint256).max);
        vm.prank(originator);
        vault.returnCapital(50_000e6);

        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        vm.warp(block.timestamp + 1 days);
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.deployed(), 42_500e6);

        uint256 s = vault.maxWithdrawShares(0, alice);
        vm.prank(alice);
        assertApproxEqAbs(vault.withdraw(0, s), 50_000e6, 1, "senior takes the idle cash ahead of the juniors");
        assertLt(vault.trancheNav(0), _share(0), "senior is now under its 31,875 share of the 42,500 out");

        _submit(vault, _report(2, DAY2, 0, 0, 7_500e6));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "the default lifts: senior is not checked");
        assertEq(vault.trancheNav(2), 7_500e6, "equity is whole, above its 3,187.5 share");
        assertGe(vault.trancheNav(1), _share(1), "mezzanine is above its share");
    }

    function test_afterTheLiftTheTranchesReleaseNoMoreThanTheCash() public {
        _setUpLiftedPool();
        uint256 sum = vault.withdrawable(0) + vault.withdrawable(1) + vault.withdrawable(2);
        assertLe(sum, vault.idleCash() + 1, "at most the idle cash, to the unit");
    }

    function test_fixed_bobKeepsHisWindowAfterMalloryDrains() public {
        _setUpLiftedPool();
        uint256 bobBefore = vault.maxWithdrawShares(1, bob);
        vm.prank(mallory);
        vault.withdraw(1, 1);
        uint256 e = vault.maxWithdrawShares(2, mallory);
        if (e != 0) {
            vm.prank(mallory);
            vault.withdraw(2, e);
        }
        uint256 m = vault.maxWithdrawShares(1, mallory);
        if (m != 0) {
            vm.prank(mallory);
            vault.withdraw(1, m);
        }
        assertEq(vault.maxWithdrawShares(1, bob), bobBefore, "bob's window is untouched");
        vm.prank(bob);
        vault.withdraw(1, bobBefore);
        emit log_named_uint("bob window shares", bobBefore);
    }
}
