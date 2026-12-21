// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";

/// @notice TRUST.md, report submitter: a loss whose timelock has passed is realized at the start of the report, so the
///         outcome is the same whichever of realizeLoss and submitReport comes first. A report submitted after the
///         timelock therefore counts the write-down with that report: the capital earns that report's coupon and is
///         no longer out for the next period (Immunefi 108660 compares a report before the timelock with one after).
contract ReportRealizesDueLoss is ForgeV2Base {
    function _state() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                vault.status(),
                [vault.trancheNav(0), vault.trancheNav(1), vault.trancheNav(2)],
                [vault.writtenDown(0), vault.writtenDown(1), vault.writtenDown(2)],
                [vault.yieldPerShare(0), vault.yieldPerShare(1), vault.yieldPerShare(2)],
                [vault.couponArrears(0), vault.couponArrears(1)],
                [vault.idleCash(), vault.deployed(), vault.peakDeployed(), vault.gatheredLoss()],
                [vault.yieldReserved(), vault.residualHeld(), vault.feesAccrued(), usd.balanceOf(address(vault))]
            )
        );
    }

    function test_aReportAfterTheTimelockGivesWhatRealizeLossThenTheReportGives() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 1_000e6, 12_500e6, 0));
        (, uint256 pending, uint64 executeAfter) = vault.pendingLoss();
        assertEq(pending, 12_500e6, "the loss waits out its timelock");
        vm.warp(executeAfter);
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, 1_000e6, 0, 0);

        uint256 snap = vm.snapshotState();
        vm.prank(carol); // an equity holder, no role
        vault.realizeLoss();
        _submit(vault, r);
        bytes32 realizedFirst = _state();
        uint256 peak = vault.peakDeployed();
        vm.revertToState(snap);

        _submit(vault, r);
        assertEq(_state(), realizedFirst, "the report alone gives the same pool");
        assertEq(vault.peakDeployed(), peak);
        assertEq(peak, 87_500e6, "the written-off capital is not out for the next period");
    }
}
