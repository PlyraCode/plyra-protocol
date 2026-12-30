// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base, Days} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice Immunefi 108793 over random histories: a report never pays equity while it leaves a senior or mezzanine
///         coupon unpaid, unless it lands past a pending loss's timelock, when that loss ends before the report does
///         anything else (TRUST.md, report submitter).
contract HeldCashAfterCouponsFuzz is ForgeV2Base {
    uint256 public byRecovery;
    uint256 public byTimelock;
    uint256 public other;

    function _mk(uint256 z) internal {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 1 days);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, uint64(1 days * (1 + z % 5))), _proofs(DAY0)));
        vm.stopPrank();
        _deposit(alice, 0, 750_000e6);
        _deposit(bob, 1, 175_000e6);
        _deposit(carol, 2, 75_000e6);
        _fund(originator, 100_000_000e6);
        vm.prank(originator);
        vault.drawdown(1_000_000e6 - z % 200_000e6);
    }

    function run(uint256 seed) public {
        _mk(uint256(keccak256(abi.encode(seed, "mk"))));
        uint32 p;
        uint256 t = NOW + 1 days;
        for (uint256 i; i < 14; ++i) {
            uint256 z = uint256(keccak256(abi.encode(seed, i)));
            uint32 day = uint32(20_261_102 + i);
            t = Days.start(day) + 1 days + z % 20 hours;
            vm.warp(t);
            uint256 op = (z >> 32) % 8;
            (, uint256 pend, uint64 at) = vault.pendingLoss();
            if (op == 0 && pend != 0 && t >= at) vault.realizeLoss();
            if (op == 1 && pend != 0 && t < at) {
                uint256 id = vault.lossId();
                vm.prank(guardian);
                vault.vetoLoss(id);
            }
            if (op == 2) _out(alice, 0);
            if (op == 3) _out(carol, 2);
            if (op == 4) _out(bob, 1);
            if (op == 5 && pend == 0) {
                uint256 room = vault.deployed() - vault.gatheredLoss();
                if (room > 1e6) {
                    vm.prank(originator);
                    vault.returnCapital(1 + (z >> 40) % (room / 3));
                }
            }
            _sealDay(day);
            _rep(++p, day, uint256(keccak256(abi.encode(z))));
        }
    }

    function _out(address who, uint8 tr) internal {
        uint256 s = vault.maxWithdrawShares(tr, who);
        if (s < 2) return;
        vm.prank(who);
        vault.withdraw(tr, s / 2);
    }

    function _rep(uint32 p, uint32 day, uint256 z) internal {
        ForgeVaultV2.PerformanceReport memory r = _report(p, day, 0, 0, 0);
        r.periodDays = 1;
        uint256 room = vault.deployed() - vault.gatheredLoss();
        r.interest = z % 3 == 0 ? 0 : (z >> 8) % (z % 3 == 1 ? 400e6 : 8_000e6);
        if ((z >> 80) % 3 == 0) r.defaulted = (z >> 88) % (room / ((z >> 84) % 2 == 0 ? 500 : 20) + 1);
        if ((z >> 120) % 3 == 0) {
            uint256 g = vault.gatheredLoss() + r.defaulted;
            r.recovered = (z >> 124) % 2 == 0 ? g : (z >> 128) % (g + 1_000e6);
        }
        (, uint256 pend, uint64 at) = vault.pendingLoss();
        bool due = pend != 0 && vm.getBlockTimestamp() >= at;
        uint256 y = vault.yieldPerShare(2);
        _submit(vault, r);
        if (vault.yieldPerShare(2) == y || vault.couponArrears(0) + vault.couponArrears(1) == 0) return;
        if (due) ++byTimelock;
        else if (pend != 0) ++byRecovery;
        else ++other;
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_equityIsPaidOverAnUnpaidCouponOnlyPastATimelock(uint256 seed) public {
        run(seed);
        assertEq(byRecovery, 0, "a recovery ended the loss");
        assertEq(other, 0);
    }
}
