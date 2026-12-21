// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base, Days} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";

/// @notice TRUST.md, exit windows: a report opens a new window, and in each window every holder of a tranche can take
///         the same fraction of their shares, the fraction the tranche can release then. A holder who uses every window
///         therefore takes more of the idle cash over time than one who uses none, and a holder who uses each window
///         too ends level (Immunefi 108679).
contract ExitWindowsAcrossReportsTest is ForgeV2Base {
    address internal ann = makeAddr("ann"); // senior
    uint32[] internal rdays;
    uint256 internal nextDay;

    function setUp() public override {
        super.setUp();
        uint256 d0 = Days.number(DAY0);
        for (uint256 i = 0; i < 8; ++i) {
            uint32 day = _ymd(d0 + 2 + 3 * i);
            _sealDay(day);
            rdays.push(day);
        }
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 1 days);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 days), _proofs(DAY0)));
        vm.stopPrank();
    }

    function _ymd(uint256 z) internal pure returns (uint32) {
        z += 719_468;
        uint256 era = z / 146_097;
        uint256 doe = z - era * 146_097;
        uint256 yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        uint256 y = yoe + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        uint256 d = doy - (153 * mp + 2) / 5 + 1;
        uint256 m = mp < 10 ? mp + 3 : mp - 9;
        if (m <= 2) y += 1;
        return uint32(y * 10_000 + m * 100 + d);
    }

    /// @dev The next sealed day's report with nothing to pay in but `defaulted`, signed by the publisher.
    function _next(uint256 defaulted) internal {
        uint32 day = rdays[nextDay++];
        uint256 dn = Days.number(day);
        if (block.timestamp < dn * 1 days) vm.warp(dn * 1 days + 1 hours);
        ForgeVaultV2.PerformanceReport memory r = ForgeVaultV2.PerformanceReport({
            period: vault.lastPeriod() + 1,
            asOfDay: day,
            periodDays: uint16(dn - vault.lastCountedDay()),
            loanCount: uint32(POOL_LOANS),
            validUntil: uint64(block.timestamp + 7 days),
            loansRoot: _poolRoot(day),
            scheduled: 0,
            interest: 0,
            principal: 0,
            delinquent: 0,
            defaulted: defaulted,
            recovered: 0
        });
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(publisherPk, vault.reportDigest(r));
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(day);
        vm.prank(originator);
        vault.submitReport(r, proofs, abi.encodePacked(rr, ss, vv));
    }

    function _take(address who) internal returns (uint256 got) {
        uint256 s = vault.maxWithdrawShares(0, who);
        if (s == 0) return 0;
        vm.prank(who);
        got = vault.withdraw(0, s);
    }

    /// @dev Senior 37,500 each for ann and dave, mezzanine 17,500, equity 7,500; 70,000 out and 30,000 idle. A 6,000
    ///      loss leaves equity under half its allocation of the capital out: Defaulted.
    function _defaulted() internal {
        _deposit(ann, 0, 37_500e6);
        _deposit(dave, 0, 37_500e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(70_000e6);
        _next(6_000e6);
        (,, uint64 ea) = vault.pendingLoss();
        vm.warp(ea);
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.idleCash(), 30_000e6);
        assertEq(vault.trancheNav(0), 75_000e6);
    }

    function test_eachReportOpensAWindowWithTheSameFractionForEveryHolder() public {
        _defaulted();
        // Window 1: 30,000 idle over 75,000 of senior NAV, two fifths of each holder's shares.
        assertEq(vault.maxWithdrawShares(0, ann), 15_000e6);
        assertEq(vault.maxWithdrawShares(0, dave), 15_000e6);
        assertEq(_take(dave), 15_000e6);
        assertEq(vault.maxWithdrawShares(0, dave), 0, "dave has used this window");
        assertEq(vault.maxWithdrawShares(0, ann), 15_000e6, "ann's fraction stays for her through the window");

        // Window 2, opened by the next report: 15,000 idle over 60,000, a quarter of each holder's shares.
        _next(0);
        assertEq(vault.maxWithdrawShares(0, ann), 9_375e6);
        assertEq(vault.maxWithdrawShares(0, dave), 5_625e6);
        assertEq(_take(dave), 5_625e6);
        assertEq(vault.maxWithdrawShares(0, ann), 9_375e6, "and again");
        assertEq(vault.idleCash(), 9_375e6, "what is left is ann's fraction of this window's cash");

        // Window 3: 9,375 idle over 54,375.
        _next(0);
        assertEq(_take(dave), 2_909_482758);
    }

    function test_aHolderWhoUsesEveryWindowTooEndsLevel() public {
        _defaulted();
        uint256 a;
        uint256 d;
        for (uint256 w = 0; w < 6; ++w) {
            if (w != 0) _next(0);
            a += _take(ann);
            d += _take(dave);
        }
        assertEq(a, d, "level");
        assertEq(a, 15_000e6, "each has half of the idle cash");
        assertEq(vault.idleCash(), 0);
    }
}
