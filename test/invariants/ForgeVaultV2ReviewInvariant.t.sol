// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ForgeVaultV2} from "../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../src/forge/ForgeFactoryV2.sol";
import {PortfolioSeal} from "../../src/attest/PortfolioSeal.sol";
import {MockStablecoin} from "../forge/v2/MockStablecoin.sol";
import {Days} from "../forge/v2/ForgeV2Base.sol";

/// @notice From the fifth internal pre-audit review. Differences from ForgeVaultV2Invariant's handler: reports carry
///         delinquency, holders withdraw partial amounts, six holders (two per tranche), a 2% protocol fee, and each
///         report and end of a loss checks the default rule.
contract ReviewHandler is Test {
    bytes32 public constant TENANT = keccak256("lender");
    uint256 constant PUBLISHER_PK = 0xA11CE;

    ForgeVaultV2 public v;
    PortfolioSeal public seal;
    MockStablecoin public usd;
    address public originator;
    address public guardian;
    address[6] public actors;

    uint32 public day;
    uint256 public ghostDeposited;
    uint256 public ghostWithdrawn;
    uint256 public ghostClaimed;
    uint256 public ghostDonated;
    bool public ghostOrderViolated;
    bool public ghostSubordinationViolated;
    bool public ghostStatusRuleViolated;
    bool public ghostActiveWithThinEquity;
    bool public ghostJuniorAheadOfSenior;
    bool public ghostWithdrawBelowAllocation;
    bool public ghostDefaultNotLifted;
    string public lastViolation;
    mapping(bytes4 => uint256) public calls;

    constructor(ForgeVaultV2 v_, PortfolioSeal seal_, MockStablecoin usd_, address o, address g, uint32 startDay) {
        v = v_;
        seal = seal_;
        usd = usd_;
        originator = o;
        guardian = g;
        day = startDay;
        for (uint256 i = 0; i < 6; ++i) {
            actors[i] = makeAddr(string(abi.encodePacked("a", i)));
            vm.prank(actors[i]);
            usd.approve(address(v), type(uint256).max);
        }
        vm.prank(originator);
        usd.approve(address(v), type(uint256).max);
    }

    function actorCount() external pure returns (uint256) {
        return 6;
    }

    function deposit(uint256 who, uint8 t, uint256 amt) external {
        if (v.status() != ForgeVaultV2.Status.Open) return;
        t = uint8(bound(t, 0, 2));
        address a = actors[who % 6];
        uint256 cap = v.capacity() * v.allocationBps(t) / 10_000;
        uint256 nav = v.trancheNav(t);
        if (nav >= cap) return;
        amt = bound(amt, 1, cap - nav);
        usd.mint(a, amt);
        vm.prank(a);
        v.deposit(t, amt);
        ghostDeposited += amt;
        calls[this.deposit.selector]++;
    }

    function withdraw(uint256 who, uint8 t, uint256 shares) external {
        t = uint8(bound(t, 0, 2));
        address a = actors[who % 6];
        uint256 max = v.maxWithdrawShares(t, a);
        if (max == 0) return;
        shares = bound(shares, 1, max);
        ForgeVaultV2.Status s = v.status();
        uint256 dep = v.deployed();
        uint256 navBefore = v.trancheNav(t);
        uint256 seniorNavBefore;
        for (uint8 i = 0; i < t; ++i) {
            seniorNavBefore += v.trancheNav(i);
        }
        uint256 idleBefore = v.idleCash();
        vm.prank(a);
        uint256 out = v.withdraw(t, shares);
        ghostWithdrawn += out;
        calls[this.withdraw.selector]++;
        if (out == 0) return;
        // TRUST: in Active a tranche never withdraws below its allocation of the capital out.
        if (s == ForgeVaultV2.Status.Active || s == ForgeVaultV2.Status.Open) {
            uint256 alloc = Math.mulDiv(dep, v.allocationBps(t), 10_000, Math.Rounding.Ceil);
            if (navBefore >= alloc && v.trancheNav(t) < alloc) {
                ghostWithdrawBelowAllocation = true;
                lastViolation = "withdraw below allocation in Active";
            }
        }
        // TRUST: in Defaulted a junior takes only idle cash above the NAV of the tranches over it.
        if (s == ForgeVaultV2.Status.Defaulted && t != 0) {
            if (idleBefore <= seniorNavBefore || out > idleBefore - seniorNavBefore) {
                ghostJuniorAheadOfSenior = true;
                lastViolation = "junior ahead of senior in Defaulted";
            }
        }
    }

    function claim(uint256 who, uint8 t) external {
        t = uint8(bound(t, 0, 2));
        vm.prank(actors[who % 6]);
        ghostClaimed += v.claimYield(t);
        calls[this.claim.selector]++;
    }

    function drawdown(uint256 amt) external {
        uint256 d = v.drawable();
        if (d == 0) return;
        amt = bound(amt, 1, d);
        // The clock runs ahead of the report calendar. The first drawdown is dated on the calendar's day, so the first
        // report's period is one capital was out for.
        uint256 clock = vm.getBlockTimestamp(); // block.timestamp would be read again after the warp
        bool first = v.status() == ForgeVaultV2.Status.Open;
        if (first) vm.warp(Days.start(day));
        vm.prank(originator);
        v.drawdown(amt);
        if (first) vm.warp(clock);
        for (uint8 i = 0; i < 3; ++i) {
            if (v.trancheNav(i) * 10_000 / v.allocationBps(i) + 1 < v.deployed()) ghostSubordinationViolated = true;
        }
        calls[this.drawdown.selector]++;
    }

    function returnCapital(uint256 amt) external {
        if (v.status() == ForgeVaultV2.Status.Impaired) return;
        uint256 d = v.deployed() - v.gatheredLoss();
        if (d == 0) return;
        amt = bound(amt, 1, d);
        usd.mint(originator, amt);
        vm.prank(originator);
        v.returnCapital(amt);
        calls[this.returnCapital.selector]++;
    }

    function _nextDay() internal {
        uint32 y = day / 10_000;
        uint32 m = (day / 100) % 100;
        uint32 d = day % 100;
        d++;
        if (d > 28) {
            d = 1;
            m++;
        }
        if (m > 12) {
            m = 1;
            y++;
        }
        day = y * 10_000 + m * 100 + d;
    }

    function report(
        uint256 interest,
        uint256 principal,
        uint256 defaulted,
        uint256 recovered,
        uint256 delinquent,
        uint256 steps
    ) external {
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Open || s == ForgeVaultV2.Status.Matured) return;
        interest = bound(interest, 0, 20_000e6);
        recovered = bound(recovered, 0, 30_000e6);
        uint256 room = v.deployed() - v.gatheredLoss();
        principal = bound(principal, 0, room);
        defaulted = bound(defaulted, 0, room - principal);
        delinquent = bound(delinquent, 0, v.deployed() * 2);
        _submit(interest, principal, defaulted, recovered, delinquent, bound(steps, 1, 28));
        calls[this.report.selector]++;
    }

    function _submit(
        uint256 interest,
        uint256 principal,
        uint256 defaulted,
        uint256 recovered,
        uint256 delinquent,
        uint256 periodDays
    ) public {
        for (uint256 i = 0; i < periodDays; ++i) {
            _nextDay();
        }
        ForgeVaultV2.LoanProof[] memory p = new ForgeVaultV2.LoanProof[](1);
        p[0].salt = keccak256("salt0");
        p[0].recordHash = keccak256(abi.encode("rec", day));
        bytes32 leaf = seal.leaf(TENANT, day, p[0].salt, p[0].recordHash);
        vm.prank(vm.addr(PUBLISHER_PK));
        seal.publish(TENANT, day, leaf, bytes32(0), keccak256("f"), keccak256("c"), 1, 0);
        ForgeVaultV2.PerformanceReport memory r = ForgeVaultV2.PerformanceReport({
            period: v.lastPeriod() + 1,
            asOfDay: day,
            periodDays: uint16(periodDays),
            loanCount: 1,
            validUntil: uint64(block.timestamp),
            loansRoot: leaf,
            scheduled: interest,
            interest: interest,
            principal: principal,
            delinquent: delinquent,
            defaulted: defaulted,
            recovered: recovered
        });
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(PUBLISHER_PK, v.reportDigest(r));
        usd.mint(originator, 3_000_000e6);
        vm.prank(originator);
        v.submitReport(r, p, abi.encodePacked(rr, ss, vv));
        _checkLift();
    }

    /// @dev TRUST: a pool stays Defaulted until, at a report or the end of a loss, every write-down is cleared and
    ///      mezzanine's and equity's NAV are each at their allocation of the capital out. So right after either,
    ///      Defaulted means something is still owed. Between them a capital return can meet the conditions without
    ///      lifting the default.
    function _checkLift() internal {
        if (v.status() != ForgeVaultV2.Status.Defaulted) return;
        uint256 share = Math.mulDiv(v.deployed(), v.allocationBps(2), 10_000, Math.Rounding.Ceil);
        uint256 mezzShare = Math.mulDiv(v.deployed(), v.allocationBps(1), 10_000, Math.Rounding.Ceil);
        if (v.trancheNav(1) < mezzShare) return;
        if (v.writtenDown(0) + v.writtenDown(1) + v.writtenDown(2) == 0 && v.trancheNav(2) >= share) {
            ghostDefaultNotLifted = true;
            lastViolation = "Defaulted with nothing owed after a report or the end of a loss";
        }
    }

    function realize() external {
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0) return;
        if (block.timestamp < after_) vm.warp(after_);
        uint256[3] memory b = [v.trancheNav(0), v.trancheNav(1), v.trancheNav(2)];
        v.realizeLoss();
        _checkLift();
        uint256[3] memory a = [v.trancheNav(0), v.trancheNav(1), v.trancheNav(2)];
        if (a[1] < b[1] && a[2] != 0) ghostOrderViolated = true;
        if (a[0] < b[0] && (a[1] != 0 || a[2] != 0)) ghostOrderViolated = true;
        calls[this.realize.selector]++;
    }

    function veto(uint256 seed) external {
        if (seed % 4 != 0) return;
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0 || block.timestamp >= after_) return;
        uint256 vetoId3 = v.lossId();
        vm.prank(guardian);
        v.vetoLoss(vetoId3);
        _checkLift();
        calls[this.veto.selector]++;
    }

    function close(uint256 seed) external {
        if (seed % 32 != 0) return;
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Impaired || s == ForgeVaultV2.Status.Matured || v.deployed() != 0) return;
        for (uint8 t = 0; t < 3; ++t) {
            if (v.couponArrears(t) + v.writtenDown(t) != 0) return;
        }
        if (v.peakDeployed() != 0 && v.totalNav() != 0) return;
        vm.prank(originator);
        v.close();
        calls[this.close.selector]++;
    }

    function donate(uint256 amt) external {
        amt = bound(amt, 1, 10_000e6);
        usd.mint(address(v), amt);
        ghostDonated += amt;
        calls[this.donate.selector]++;
    }

    function warp(uint32 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 7 days));
    }
}

contract ForgeVaultV2ReviewInvariant is Test {
    ForgeVaultV2 v;
    MockStablecoin usd;
    ReviewHandler h;

    function _terms() internal pure virtual returns (uint16[3] memory a, uint32[3] memory r, uint256 cap) {
        return ([uint16(7500), uint16(1750), uint16(750)], [uint32(600), uint32(1100), uint32(2000)], 1_000_000e6);
    }

    function setUp() public {
        vm.warp(1_893_456_000); // January 1, 2030
        (uint16[3] memory a, uint32[3] memory r, uint256 cap) = _terms();
        address o = makeAddr("originator");
        address g = makeAddr("guardian");
        uint256 pk = 0xA11CE;
        bytes32 tenant = keccak256("lender");
        PortfolioSeal seal = new PortfolioSeal(address(this));
        seal.setTenant(tenant, vm.addr(pk), address(0));
        usd = new MockStablecoin();
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), g, makeAddr("treasury"), 200, 60);
        f.setSealApproved(address(seal), true);

        uint32 day0 = 20_270_101;
        ForgeVaultV2.LoanProof[] memory p = new ForgeVaultV2.LoanProof[](1);
        p[0].salt = keccak256("salt0");
        p[0].recordHash = keccak256("rec0");
        bytes32 leaf = seal.leaf(tenant, day0, p[0].salt, p[0].recordHash);
        vm.prank(vm.addr(pk));
        seal.publish(tenant, day0, leaf, bytes32(0), keccak256("f"), keccak256("c"), 1, 0);

        v = ForgeVaultV2(
            f.createPool(
                ForgeFactoryV2.CreatePoolParams({
                    originator: o,
                    seal: address(seal),
                    tenant: tenant,
                    sealDay: day0,
                    poolLabel: "inv",
                    capacity: cap,
                    allocationBps: a,
                    aprBps: r,
                    lossTimelock: 1 hours
                }),
                p
            )
        );
        h = new ReviewHandler(v, seal, usd, o, g, day0);
        targetContract(address(h));
        bytes4[] memory direct = new bytes4[](1);
        direct[0] = h._submit.selector;
        excludeSelector(FuzzSelector({addr: address(h), selectors: direct}));
    }

    function invariant_books() public view {
        assertEq(v.trancheNav(0) + v.trancheNav(1) + v.trancheNav(2), v.idleCash() + v.deployed(), "nav = idle + deployed");
        assertEq(
            usd.balanceOf(address(v)),
            v.idleCash() + v.yieldReserved() + v.feesAccrued() + v.residualHeld() + h.ghostDonated(),
            "balance accounts for everything"
        );
        assertEq(h.ghostDeposited() + v.totalRestored() - h.ghostWithdrawn() - v.totalLossRealized(), v.totalNav());
        assertEq(v.totalDistributed() - h.ghostClaimed(), v.yieldReserved());
        (, uint256 pending,) = v.pendingLoss();
        assertLe(pending, v.gatheredLoss(), "pending <= gathered");
        assertLe(v.gatheredLoss(), v.deployed(), "gathered <= deployed");
    }

    function invariant_claimsCovered() public view {
        uint256 claimable;
        for (uint8 t = 0; t < 3; ++t) {
            uint256 sum;
            for (uint256 i = 0; i < 6; ++i) {
                address a = h.actors(i);
                sum += v.sharesOf(t, a);
                claimable += v.claimableYield(t, a);
            }
            assertEq(sum, v.totalShares(t));
            if (v.totalShares(t) == 0) {
                assertEq(v.writtenDown(t), 0, "no holders, no write-down");
                assertEq(v.couponArrears(t), 0, "no holders, no arrears");
                assertEq(v.trancheNav(t), 0, "no holders, no nav");
            }
        }
        assertLe(claimable, v.yieldReserved());
    }

    function invariant_statusShape() public view {
        ForgeVaultV2.Status s = v.status();
        (, uint256 pending,) = v.pendingLoss();
        assertEq(s == ForgeVaultV2.Status.Impaired, pending != 0, "impaired iff pending");
        if (s != ForgeVaultV2.Status.Impaired) assertEq(v.residualHeld(), 0, "held cash only while pending");
        if (s == ForgeVaultV2.Status.Open) {
            assertEq(v.deployed(), 0);
            assertEq(v.peakDeployed(), 0);
        }
        if (s == ForgeVaultV2.Status.Active) {
            assertEq(v.writtenDown(0) + v.writtenDown(1), 0, "Active has no senior or mezz write-down");
            if (v.deployed() != 0) assertGt(v.trancheNav(2), 0, "Active with capital out has equity");
        }
    }

    /// TRUST: right after a report or the end of a loss, Defaulted means a write-down remains or mezzanine or equity is
    /// short of its allocation of the capital out (ReviewHandler._checkLift).
    function invariant_defaultedMeansSomethingIsOwed() public view {
        assertFalse(h.ghostDefaultNotLifted(), h.lastViolation());
    }

    function invariant_withdrawableWithinIdle() public view {
        if (v.status() == ForgeVaultV2.Status.Impaired) {
            assertEq(v.withdrawable(0) + v.withdrawable(1) + v.withdrawable(2), 0);
            return;
        }
        for (uint8 t = 0; t < 3; ++t) {
            assertLe(v.withdrawable(t), v.idleCash(), "a tranche's limit within idle");
            assertLe(v.withdrawable(t), v.trancheNav(t), "a tranche's limit within its nav");
        }
        if (v.status() == ForgeVaultV2.Status.Defaulted) {
            // TRUST: a junior takes only idle cash above the NAV of the tranches over it.
            uint256 idle = v.idleCash();
            uint256 ahead;
            for (uint8 t = 0; t < 3; ++t) {
                uint256 room = idle > ahead ? idle - ahead : 0;
                assertLe(v.withdrawable(t), room, "junior limited to idle above seniors");
                ahead += v.trancheNav(t);
            }
        }
    }

    function invariant_handlerFlags() public view {
        assertFalse(h.ghostOrderViolated(), "loss order");
        assertFalse(h.ghostSubordinationViolated(), "drawdown subordination");
        assertFalse(h.ghostWithdrawBelowAllocation(), h.lastViolation());
        assertFalse(h.ghostJuniorAheadOfSenior(), h.lastViolation());
    }

    function _realizeIfPending() internal {
        for (;;) {
            (, uint256 pending, uint64 after_) = v.pendingLoss();
            if (pending == 0) return;
            if (block.timestamp < after_) vm.warp(after_);
            v.realizeLoss();
        }
    }

    /// After any sequence: capital back and everyone can leave with what the books say.
    function afterInvariant() public {
        _realizeIfPending();
        uint256 d = v.deployed() - v.gatheredLoss();
        if (d != 0) h.returnCapital(d);
        if (v.gatheredLoss() != 0) {
            h._submit(0, 0, 0, 0, 0, 1);
            _realizeIfPending();
        }
        assertEq(v.deployed(), 0, "all capital accounted for");
        uint256 paid;
        for (uint8 t = 0; t < 3; ++t) {
            for (uint256 i = 0; i < 6; ++i) {
                address a = h.actors(i);
                uint256 s = v.sharesOf(t, a);
                if (s == 0) continue;
                uint256 expect = v.previewWithdraw(t, s);
                vm.prank(a);
                paid += v.withdraw(t, s);
                assertEq(usd.balanceOf(a) >= expect, true);
            }
        }
        assertEq(v.totalNav(), 0, "everyone left");
        assertEq(v.idleCash(), 0, "no idle left behind");
    }
}

/// @notice Same harness, the widest equity band (50/30/20) and a small pool, so losses and recoveries are large
///         against the capital out and the Defaulted paths are reached more often.
contract ForgeVaultV2ReviewInvariantWideEquity is ForgeVaultV2ReviewInvariant {
    function _terms() internal pure override returns (uint16[3] memory a, uint32[3] memory r, uint256 cap) {
        return ([uint16(5000), uint16(3000), uint16(2000)], [uint32(800), uint32(1500), uint32(3000)], 60_000e6);
    }
}

/// @notice The thinnest equity band (85/10/5), high APRs, small pool.
contract ForgeVaultV2ReviewInvariantThinEquity is ForgeVaultV2ReviewInvariant {
    function _terms() internal pure override returns (uint16[3] memory a, uint32[3] memory r, uint256 cap) {
        return ([uint16(8500), uint16(1000), uint16(500)], [uint32(5000), uint32(9000), uint32(100_000)], 60_000e6);
    }
}
