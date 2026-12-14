// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {console2} from "@forge-std/console2.sol";
import {ForgeVaultV2} from "../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../src/forge/ForgeFactoryV2.sol";
import {PortfolioSeal} from "../../src/attest/PortfolioSeal.sol";
import {MockStablecoin} from "../forge/v2/MockStablecoin.sol";
import {Days} from "../forge/v2/ForgeV2Base.sol";

contract VaultHandler is Test {
    bytes32 public constant TENANT = keccak256("lender");
    uint256 constant PUBLISHER_PK = 0xA11CE;

    ForgeVaultV2 public v;
    PortfolioSeal public seal;
    MockStablecoin public usd;
    address public originator;
    address public guardian;
    address[4] public actors;

    uint32 public day;
    uint256 public ghostDeposited;
    uint256 public ghostWithdrawn;
    uint256 public ghostClaimed;
    uint256 public ghostDonated;
    bool public ghostOrderViolated;
    bool public ghostSubordinationViolated;
    mapping(bytes4 => uint256) public calls;

    constructor(ForgeVaultV2 v_, PortfolioSeal seal_, MockStablecoin usd_, address o, address g, uint32 startDay) {
        v = v_;
        seal = seal_;
        usd = usd_;
        originator = o;
        guardian = g;
        day = startDay;
        actors = [makeAddr("a0"), makeAddr("a1"), makeAddr("a2"), makeAddr("a3")];
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(actors[i]);
            usd.approve(address(v), type(uint256).max);
        }
        vm.prank(originator);
        usd.approve(address(v), type(uint256).max);
    }

    function actorCount() external pure returns (uint256) {
        return 4;
    }

    function deposit(uint256 who, uint8 t, uint256 amt) external {
        if (v.status() != ForgeVaultV2.Status.Open) return;
        t = uint8(bound(t, 0, 2));
        address a = actors[who % 4];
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
        address a = actors[who % 4];
        uint256 max = v.maxWithdrawShares(t, a);
        if (max == 0) return;
        shares = bound(shares, 1, max);
        if (v.previewWithdraw(t, shares) == 0) return;
        vm.prank(a);
        ghostWithdrawn += v.withdraw(t, shares);
        calls[this.withdraw.selector]++;
    }

    function claim(uint256 who, uint8 t) external {
        t = uint8(bound(t, 0, 2));
        vm.prank(actors[who % 4]);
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
        // Right after a drawdown every tranche must cover its allocation of deployed capital.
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

    function report(uint256 interest, uint256 principal, uint256 defaulted, uint256 recovered, uint256 steps) external {
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Open || s == ForgeVaultV2.Status.Matured) return;
        interest = bound(interest, 0, 200_000e6);
        recovered = bound(recovered, 0, 50_000e6);
        // A signed report stays inside the capital that is out, or the pool refuses it.
        uint256 room = v.deployed() - v.gatheredLoss();
        principal = bound(principal, 0, room);
        defaulted = bound(defaulted, 0, room - principal);
        _submit(interest, principal, defaulted, recovered, bound(steps, 1, 28));
        calls[this.report.selector]++;
    }

    function _submit(uint256 interest, uint256 principal, uint256 defaulted, uint256 recovered, uint256 periodDays)
        public
    {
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
            delinquent: 0,
            defaulted: defaulted,
            recovered: recovered
        });
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(PUBLISHER_PK, v.reportDigest(r));
        usd.mint(originator, 3_000_000e6);
        vm.prank(originator);
        v.submitReport(r, p, abi.encodePacked(rr, ss, vv));
    }

    function realize() external {
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0) return;
        if (block.timestamp < after_) vm.warp(after_);
        uint256[3] memory b = [v.trancheNav(0), v.trancheNav(1), v.trancheNav(2)];
        v.realizeLoss();
        uint256[3] memory a = [v.trancheNav(0), v.trancheNav(1), v.trancheNav(2)];
        if (a[1] < b[1] && a[2] != 0) ghostOrderViolated = true;
        if (a[0] < b[0] && (a[1] != 0 || a[2] != 0)) ghostOrderViolated = true;
        calls[this.realize.selector]++;
    }

    function veto(uint256 seed) external {
        if (seed % 4 != 0) return;
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0 || block.timestamp >= after_) return;
        uint256 vetoId1 = v.lossId();
        vm.prank(guardian);
        v.vetoLoss(vetoId1);
        calls[this.veto.selector]++;
    }

    function close(uint256 seed) external {
        if (seed % 32 != 0) return;
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Impaired || s == ForgeVaultV2.Status.Matured || v.deployed() != 0) return;
        for (uint8 t = 0; t < 3; ++t) {
            if (v.couponArrears(t) + v.writtenDown(t) != 0) return;
        }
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

/// @notice Stateful fuzz of the accounting invariants against the real PortfolioSeal, a USDC-style token and a 2%
///         protocol fee.
contract ForgeVaultInvariant is Test {
    ForgeVaultV2 v;
    MockStablecoin usd;
    VaultHandler h;

    function setUp() public {
        vm.warp(1_893_456_000); // January 1, 2030, so every day the handler reaches is in the past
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
                    capacity: 1_000_000e6,
                    allocationBps: [uint16(7500), uint16(1750), uint16(750)],
                    aprBps: [uint32(600), uint32(1100), uint32(2000)],
                    lossTimelock: 1 hours
                }),
                p
            )
        );
        h = new VaultHandler(v, seal, usd, o, g, day0);
        targetContract(address(h));
        bytes4[] memory direct = new bytes4[](1);
        direct[0] = h._submit.selector;
        excludeSelector(FuzzSelector({addr: address(h), selectors: direct}));
    }

    function invariant_navEqualsIdlePlusDeployed() public view {
        assertEq(v.trancheNav(0) + v.trancheNav(1) + v.trancheNav(2), v.idleCash() + v.deployed());
    }

    function invariant_balanceCoversIdleAndYield() public view {
        assertGe(usd.balanceOf(address(v)), v.idleCash() + v.yieldReserved() + v.feesAccrued() + v.residualHeld());
    }

    function invariant_balanceExactlyAccountsForEverything() public view {
        assertEq(
            usd.balanceOf(address(v)), v.idleCash() + v.yieldReserved() + v.feesAccrued() + v.residualHeld() + h.ghostDonated()
        );
    }

    function invariant_navConservation() public view {
        assertEq(h.ghostDeposited() + v.totalRestored() - h.ghostWithdrawn() - v.totalLossRealized(), v.totalNav());
    }

    function invariant_yieldConservation() public view {
        assertEq(v.totalDistributed() - h.ghostClaimed(), v.yieldReserved());
    }

    function invariant_sharesSumAndClaimsCovered() public view {
        uint256 claimable;
        for (uint8 t = 0; t < 3; ++t) {
            uint256 sum;
            for (uint256 i = 0; i < 4; ++i) {
                address a = h.actors(i);
                sum += v.sharesOf(t, a);
                claimable += v.claimableYield(t, a);
            }
            assertEq(sum, v.totalShares(t));
        }
        assertLe(claimable, v.yieldReserved(), "claims never exceed the reserve");
    }

    function invariant_impairedIffLossPending() public view {
        (, uint256 pending,) = v.pendingLoss();
        assertEq(v.status() == ForgeVaultV2.Status.Impaired, pending != 0);
    }

    function invariant_lossOrderAndDrawdownSubordination() public view {
        assertFalse(h.ghostOrderViolated());
        assertFalse(h.ghostSubordinationViolated());
    }

    /// Idle cash cannot be stranded. In Defaulted the top tranche with NAV can reach it; otherwise the tranches
    /// together reach all but rounding dust and what stays behind a gathered loss.
    function invariant_idleIsReachable() public view {
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Impaired) return;
        uint256 idle = v.idleCash();
        if (s == ForgeVaultV2.Status.Defaulted) {
            for (uint8 t = 0; t < 3; ++t) {
                if (v.trancheNav(t) == 0) continue;
                uint256 nav = v.trancheNav(t);
                assertEq(v.withdrawable(t), idle < nav ? idle : nav);
                return;
            }
            return;
        }
        assertGe(v.withdrawable(0) + v.withdrawable(1) + v.withdrawable(2) + 3 + v.gatheredLoss(), idle);
    }

    /// In a default a junior tranche takes only idle cash above the NAV of the tranches over it (TRUST.md), so it never
    /// leaves ahead of them.
    function invariant_defaultPaysInOrder() public view {
        if (v.status() != ForgeVaultV2.Status.Defaulted) return;
        uint256 idle = v.idleCash();
        uint256 ahead = v.trancheNav(0);
        for (uint8 t = 1; t < 3; ++t) {
            assertLe(v.withdrawable(t), idle > ahead ? idle - ahead : 0, "a junior tranche ahead of the tranches over it");
            ahead += v.trancheNav(t);
        }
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
        if (d != 0) {
            h.returnCapital(d);
        }
        // What gathered behind a pending loss, or below the floor, queues with the next report.
        if (v.gatheredLoss() != 0) {
            h._submit(0, 0, 0, 0, 1);
            _realizeIfPending();
        }
        uint256 paid;
        uint256 navBefore = v.totalNav();
        // Three passes: a holder of a few shares can floor to zero until the larger holder has left.
        for (uint256 pass = 0; pass < 3; ++pass) {
            for (uint8 t = 0; t < 3; ++t) {
                for (uint256 i = 0; i < 4; ++i) {
                    address a = h.actors(i);
                    uint256 s = v.sharesOf(t, a);
                    if (s != 0 && v.previewWithdraw(t, s) != 0) {
                        vm.prank(a);
                        paid += v.withdraw(t, s);
                    }
                    vm.prank(a);
                    v.claimYield(t);
                }
            }
        }
        uint256 dust = navBefore - paid;
        assertLe(dust, 9, "at most rounding dust of NAV is left behind");
        assertEq(v.totalNav(), dust);
        assertEq(v.idleCash(), dust);
        assertEq(
            usd.balanceOf(address(v)), dust + v.yieldReserved() + v.feesAccrued() + h.ghostDonated(), "only dust and donations remain"
        );
        assertLe(v.yieldReserved(), (v.lastPeriod() + 1) * 16, "reserve dust is rounding only");
    }
}
