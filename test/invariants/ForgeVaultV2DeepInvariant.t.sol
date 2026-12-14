// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {ForgeVaultV2} from "../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../src/forge/ForgeFactoryV2.sol";
import {PortfolioSeal} from "../../src/attest/PortfolioSeal.sol";
import {MockStablecoin} from "../forge/v2/MockStablecoin.sol";
import {Days} from "../forge/v2/ForgeV2Base.sol";

/// @dev Reaches losses, restorations and defaults: delinquent figures, the maximum fee, a mid-range timelock, more
///      holders per tranche, deeper runs. No donations, so the balance must match to the unit.
contract DeepHandler is Test {
    bytes32 constant TENANT = keccak256("deep");
    uint256 constant PK = 0xB0B;
    ForgeVaultV2 public v;
    PortfolioSeal seal;
    MockStablecoin usd;
    address originator;
    address guardian;
    address[6] public actors;
    uint32 day;
    bool public ghostDefaultNotLifted;
    uint256[3] public ghostLeftBehind; // what leavers left in their tranche toward a gathered loss (PLYRA1-14)

    constructor(ForgeVaultV2 v_, PortfolioSeal s, MockStablecoin u, address o, address g, uint32 d) {
        v = v_;
        seal = s;
        usd = u;
        originator = o;
        guardian = g;
        day = d;
        for (uint256 i = 0; i < 6; ++i) {
            actors[i] = makeAddr(string(abi.encodePacked("r", i)));
            vm.prank(actors[i]);
            usd.approve(address(v), type(uint256).max);
        }
        vm.prank(originator);
        usd.approve(address(v), type(uint256).max);
    }

    /// @dev Three holders in each tranche, so a run's depth goes to losses, recoveries and exits, not to setup.
    function bootstrap() external {
        uint256[3] memory amt = [uint256(50_000e6), 35_000e6, 15_000e6];
        for (uint8 t = 0; t < 3; ++t) {
            for (uint256 i = 0; i < 3; ++i) {
                address a = actors[(i + t) % 6];
                usd.mint(a, amt[t]);
                vm.prank(a);
                v.deposit(t, amt[t]);
            }
        }
        vm.prank(originator);
        v.drawdown(150_000e6);
    }

    function deposit(uint256 who, uint8 t, uint256 amt) external {
        if (v.status() != ForgeVaultV2.Status.Open) return;
        t = uint8(bound(t, 0, 2));
        uint256 cap = v.capacity() * v.allocationBps(t) / 10_000;
        uint256 nav = v.trancheNav(t);
        if (nav >= cap) return;
        amt = bound(amt, 1, cap - nav);
        address a = actors[who % 6];
        usd.mint(a, amt);
        vm.prank(a);
        v.deposit(t, amt);
    }

    function withdraw(uint256 who, uint8 t, uint256 shares) external {
        t = uint8(bound(t, 0, 2));
        address a = actors[who % 6];
        uint256 max = v.maxWithdrawShares(t, a);
        if (max == 0) return;
        shares = bound(shares, 1, max); // a share worth nothing can leave too, which ends its claim
        uint256 atNav = shares * v.trancheNav(t) / v.totalShares(t);
        vm.prank(a);
        uint256 amount = v.withdraw(t, shares);
        if (atNav > amount) ghostLeftBehind[t] += atNav - amount;
    }

    function claim(uint256 who, uint8 t) external {
        t = uint8(bound(t, 0, 2));
        vm.prank(actors[who % 6]);
        v.claimYield(t);
    }

    function drawdown(uint256 amt) external {
        uint256 d = v.drawable();
        if (d == 0) return;
        amt = bound(amt, 1, d);
        vm.prank(originator);
        v.drawdown(amt);
    }

    function returnCapital(uint256 amt) external {
        if (v.status() == ForgeVaultV2.Status.Impaired) return;
        uint256 d = v.deployed() - v.gatheredLoss();
        if (d == 0) return;
        amt = bound(amt, 1, d);
        usd.mint(originator, amt);
        vm.prank(originator);
        v.returnCapital(amt);
    }

    function report(uint256 interest, uint256 principal, uint256 delinquent, uint256 defaulted, uint256 recovered)
        external
    {
        ForgeVaultV2.Status s = v.status();
        if (s == ForgeVaultV2.Status.Open || s == ForgeVaultV2.Status.Matured) return;
        interest = bound(interest, 0, 50_000e6);
        recovered = bound(recovered, 0, 80_000e6);
        uint256 room = v.deployed() - v.gatheredLoss();
        principal = bound(principal, 0, room);
        defaulted = bound(defaulted, 0, room - principal);
        delinquent = bound(delinquent, 0, 500_000e6);
        submit(interest, principal, delinquent, defaulted, recovered);
    }

    function submit(uint256 interest, uint256 principal, uint256 delinquent, uint256 defaulted, uint256 recovered)
        public
    {
        day = day % 100 < 28 ? day + 1 : (day / 100 % 100 < 12 ? (day / 100 + 1) * 100 + 1 : (day / 10_000 + 1) * 10_000 + 101);
        ForgeVaultV2.LoanProof[] memory p = new ForgeVaultV2.LoanProof[](1);
        p[0].salt = keccak256("salt0");
        p[0].recordHash = keccak256(abi.encode("rec", day));
        bytes32 leaf = seal.leaf(TENANT, day, p[0].salt, p[0].recordHash);
        vm.prank(vm.addr(PK));
        seal.publish(TENANT, day, leaf, bytes32(0), keccak256("f"), keccak256("c"), 1, 0);
        ForgeVaultV2.PerformanceReport memory r = ForgeVaultV2.PerformanceReport({
            period: v.lastPeriod() + 1,
            asOfDay: day,
            periodDays: 1,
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
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(PK, v.reportDigest(r));
        usd.mint(originator, 1_000_000e6);
        vm.prank(originator);
        v.submitReport(r, p, abi.encodePacked(rr, ss, vv));
        _checkLift();
    }

    /// @dev At a report or the end of a loss, a Defaulted pool with every write-down cleared and mezzanine's and
    ///      equity's NAV each at their allocation of the capital out is lifted.
    function _checkLift() internal {
        if (v.status() != ForgeVaultV2.Status.Defaulted) return;
        if (v.writtenDown(0) + v.writtenDown(1) + v.writtenDown(2) != 0) return;
        if (v.trancheNav(1) < (v.deployed() * v.allocationBps(1) + 9_999) / 10_000) return;
        if (v.trancheNav(2) >= (v.deployed() * v.allocationBps(2) + 9_999) / 10_000) ghostDefaultNotLifted = true;
    }

    function realize() external {
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0) return;
        if (block.timestamp < after_) vm.warp(after_);
        v.realizeLoss();
        _checkLift();
    }

    function veto(uint256 seed) external {
        if (seed % 3 != 0) return;
        (, uint256 pending, uint64 after_) = v.pendingLoss();
        if (pending == 0 || block.timestamp >= after_) return;
        uint256 vetoId2 = v.lossId();
        vm.prank(guardian);
        v.vetoLoss(vetoId2);
        _checkLift();
    }

    function fees() external {
        if (v.feesAccrued() != 0) v.collectFees();
    }

    function warp(uint32 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }
}

contract ForgeVaultV2DeepInvariant is Test {
    ForgeVaultV2 v;
    MockStablecoin usd;
    DeepHandler h;

    /// @dev The pool is created and lends on its seal day; the clock then moves to 2030, so every day the handler
    ///      reaches is in the past.
    function setUp() public {
        vm.warp(Days.start(20_270_101));
        address o = makeAddr("originator");
        address g = makeAddr("guardian");
        uint256 pk = 0xB0B;
        bytes32 tenant = keccak256("deep");
        PortfolioSeal seal = new PortfolioSeal(address(this));
        seal.setTenant(tenant, vm.addr(pk), address(0));
        usd = new MockStablecoin();
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), g, makeAddr("treasury"), 1000, 60);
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
                    poolLabel: "deep",
                    capacity: 1_000_000e6,
                    allocationBps: [uint16(5000), uint16(3500), uint16(1500)],
                    aprBps: [uint32(600), uint32(1100), uint32(2000)],
                    lossTimelock: 2 days
                }),
                p
            )
        );
        h = new DeepHandler(v, seal, usd, o, g, day0);
        h.bootstrap();
        vm.warp(1_893_456_000);
        targetContract(address(h));
        bytes4[] memory direct = new bytes4[](2);
        direct[0] = h.submit.selector;
        direct[1] = h.bootstrap.selector;
        excludeSelector(FuzzSelector({addr: address(h), selectors: direct}));
    }

    /// forge-config: default.invariant.runs = 200
    /// forge-config: default.invariant.depth = 60
    function invariant_books() public view {
        assertEq(v.trancheNav(0) + v.trancheNav(1) + v.trancheNav(2), v.idleCash() + v.deployed());
        assertEq(usd.balanceOf(address(v)), v.idleCash() + v.yieldReserved() + v.feesAccrued() + v.residualHeld());
        assertGe(v.deployed(), v.gatheredLoss());
        (, uint256 pending,) = v.pendingLoss();
        assertLe(pending, v.gatheredLoss());
        assertEq(v.status() == ForgeVaultV2.Status.Impaired, pending != 0);
        // With no loss pending, the only cash held is an amount too small to credit to equity's shares (PLYRA1-13).
        if (pending == 0) assertLt(v.residualHeld() * 1e18, v.totalShares(2) + 1);
        assertFalse(h.ghostDefaultNotLifted(), "a report or the end of a loss left a cured pool Defaulted");
        if (v.trancheNav(2) == 0 && v.deployed() != 0) {
            assertTrue(v.status() == ForgeVaultV2.Status.Defaulted || v.status() == ForgeVaultV2.Status.Impaired);
        }
        if (v.status() == ForgeVaultV2.Status.Active) {
            assertGe(v.trancheNav(2), v.deployed() * v.allocationBps(2) / 20_000, "active over a thin first loss");
        }
        for (uint8 t = 0; t < 3; ++t) {
            if (v.totalShares(t) == 0) {
                assertEq(v.trancheNav(t), 0);
                assertEq(v.couponArrears(t), 0);
                assertEq(v.writtenDown(t), 0);
            }
            // A senior or mezzanine share never comes to be worth more than the dollar it was bought for, beyond
            // rounding and what leavers left toward a gathered loss, which stays with the holders who carried it.
            // Equity can: what no claim is left on reaches it, first as NAV.
            if (t != 2) {
                assertLe(
                    v.trancheNav(t) + v.writtenDown(t),
                    v.totalShares(t) + 2 * v.lastPeriod() + 200 + h.ghostLeftBehind(t)
                );
            }
        }
    }

    function _realizeAll() internal {
        for (;;) {
            (, uint256 pending, uint64 after_) = v.pendingLoss();
            if (pending == 0) return;
            if (block.timestamp < after_) vm.warp(after_);
            v.realizeLoss();
        }
    }

    /// forge-config: default.invariant.runs = 200
    /// forge-config: default.invariant.depth = 60
    function afterInvariant() public {
        _realizeAll();
        uint256 d = v.deployed() - v.gatheredLoss();
        if (d != 0) h.returnCapital(d);
        if (v.status() != ForgeVaultV2.Status.Open) h.submit(0, 0, 0, 0, 0); // clears delinquent, queues what gathered
        _realizeAll();
        assertEq(v.deployed(), 0);
        uint256 navBefore = v.totalNav();
        uint256 paid;
        for (uint256 pass = 0; pass < 4; ++pass) {
            for (uint8 t = 0; t < 3; ++t) {
                for (uint256 i = 0; i < 6; ++i) {
                    address a = h.actors(i);
                    uint256 s = v.sharesOf(t, a);
                    if (s != 0) {
                        vm.prank(a);
                        paid += v.withdraw(t, s);
                    }
                    vm.prank(a);
                    v.claimYield(t);
                }
            }
        }
        assertLe(navBefore - paid, 15, "only rounding dust of NAV stays");
        if (v.feesAccrued() != 0) v.collectFees();
        assertEq(v.yieldReserved(), 0, "every unit of yield reached a holder");
        // Once every holder has left, nothing is owed and no pool is stuck, whatever the run did to it.
        vm.prank(v.originator());
        v.close();
        assertEq(uint8(v.status()), uint8(ForgeVaultV2.Status.Matured));
    }
}
