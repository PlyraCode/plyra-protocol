// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base, MerkleTestLib, Days} from "./ForgeV2Base.sol";
import {MockStablecoin} from "./MockStablecoin.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";
import {PortfolioSeal} from "../../../src/attest/PortfolioSeal.sol";
import {IPortfolioSeal} from "../../../src/attest/IPortfolioSeal.sol";
import {TestDollar} from "../../../src/forge/TestDollar.sol";

/// @dev Returns the capital, submits the signed report while nothing is out, redraws, all in one transaction.
contract DodgingOriginator {
    function run(
        ForgeVaultV2 v,
        TestDollar usd,
        ForgeVaultV2.PerformanceReport calldata r,
        ForgeVaultV2.LoanProof[] calldata proofs,
        bytes calldata sig
    ) external {
        uint256 d = v.deployed();
        usd.approve(address(v), d);
        v.returnCapital(d);
        v.submitReport(r, proofs, sig);
        v.drawdown(d);
    }
}

/// @notice One regression test per problem the pre-audit review found.
contract ForgeVaultV2Fixes is ForgeV2Base {
    function _realize() internal {
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
    }

    function _exit(address who, uint8 tranche) internal returns (uint256) {
        uint256 shares = vault.maxWithdrawShares(tranche, who);
        vm.prank(who);
        return vault.withdraw(tranche, shares);
    }

    function _pending() internal view returns (uint256 amount) {
        (, amount,) = vault.pendingLoss();
    }

    // ---------------------------------------------------------------- principal versus interest

    function test_principalMovesCapitalBackAndNeverReachesEquity() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.principal = 100_000e6;
        uint256 before = usd.balanceOf(originator);
        _submit(vault, r);
        assertEq(before - usd.balanceOf(originator), 100_000e6);
        assertEq(vault.deployed(), 0);
        assertEq(vault.idleCash(), 100_000e6);
        assertEq(vault.claimableYield(2, carol), 0, "equity takes none of the principal");
        assertEq(vault.maxWithdrawShares(0, alice), 75_000e6, "senior can redeem");
    }

    function test_principalAboveDeployedIsRefused() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.principal = 100_000e6 + 1;
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDeployed.selector, 100_000e6));
        vault.submitReport(r, proofs, sig);
    }

    // ---------------------------------------------------------------- unpaid coupons

    function test_unpaidCouponsCarryForwardAndPaySeniorFirstBeforeEquity() public {
        _fundAndDraw();
        uint256 periodBps = uint256(30) * 10_000 / 365;
        uint256 seniorCoupon = uint256(75_000e6) * 600 * periodBps / 1e8;
        uint256 mezzCoupon = uint256(17_500e6) * 1100 * periodBps / 1e8;

        _submit(vault, _report(1, DAY1, 100e6, 0, 0)); // short of the senior coupon
        assertEq(vault.couponArrears(0), seniorCoupon - 100e6);
        assertEq(vault.couponArrears(1), mezzCoupon);

        _submit(vault, _report(2, DAY2, 0, 0, 0)); // nothing in, a second coupon owed, no interest on the first
        assertEq(vault.couponArrears(0), 2 * seniorCoupon - 100e6);

        _submit(vault, _report(3, DAY3, 3 * seniorCoupon + 3 * mezzCoupon - 100e6 + 500e6, 0, 0));
        assertEq(vault.couponArrears(0), 0);
        assertEq(vault.couponArrears(1), 0);
        assertApproxEqAbs(vault.claimableYield(0, alice), 3 * seniorCoupon, 2);
        assertApproxEqAbs(vault.claimableYield(1, bob), 3 * mezzCoupon, 2);
        assertApproxEqAbs(vault.claimableYield(2, carol), 500e6, 2, "equity gets only what is left");
    }

    function test_whoeverLeavesTakesTheirShareOfArrears() public {
        _deposit(alice, 0, 60_000e6);
        _deposit(dave, 0, 15_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(50_000e6);
        _fund(originator, 1_000_000e6);
        _submit(vault, _report(1, DAY1, 0, 0, 0));
        uint256 owed = vault.couponArrears(0);
        // Half of senior's 75,000 is out, so each senior holder can take half their shares (PLYRA1-4).
        assertEq(vault.maxWithdrawShares(0, dave), 7_500e6);
        vm.prank(dave);
        vault.withdraw(0, 7_500e6);
        assertEq(vault.couponArrears(0), owed - owed / 10, "the tenth that left is not paid to those who stayed");
    }

    function _coupon(uint256 lent, uint256 aprBps) internal pure returns (uint256) {
        return lent * aprBps * (uint256(30) * 10_000 / 365) / 1e8;
    }

    function test_couponsAccrueOnlyOnCapitalLentOut() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(50_000e6);
        _fund(originator, 1_000_000e6);
        uint256 senior = _coupon(37_500e6, 600);
        uint256 mezz = _coupon(8_750e6, 1100);
        _submit(vault, _report(1, DAY1, 1_000e6, 0, 0));
        assertApproxEqAbs(vault.claimableYield(0, alice), senior, 2);
        assertApproxEqAbs(vault.claimableYield(1, bob), mezz, 2);
        assertApproxEqAbs(vault.claimableYield(2, carol), 1_000e6 - senior - mezz, 2, "equity takes the rest");
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
    }

    function test_nothingLentOwesNoNewCouponUntilCapitalGoesBackOut() public {
        _couponsUnpaidAndCapitalBack();
        uint256 owed = vault.couponArrears(0);
        assertEq(owed, _coupon(75_000e6, 600), "the capital was out for the period it came back in");
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        assertEq(vault.couponArrears(0), owed, "nothing was lent in period 2");
        vm.prank(originator);
        vault.drawdown(50_000e6);
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        assertEq(vault.couponArrears(0), owed + _coupon(37_500e6, 600));
    }

    function test_aWriteDownLeavesTheSeniorCouponOnWhatSeniorStillHasOut() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0));
        _realize();
        assertEq(vault.deployed(), 90_000e6);
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        assertEq(vault.couponArrears(0), 3 * _coupon(75_000e6, 600), "the loss fell on the tranches under senior");
        // The 2,500 written off mezzanine in period 2 was lent for it and earns its coupon (PLYRA1-11).
        assertEq(vault.couponArrears(1), 2 * _coupon(17_500e6, 1100) + _coupon(15_000e6, 1100));

        uint32 day4 = DAY3 + 1;
        uint32 day5 = 20_261_101;
        _sealDay(day4);
        _sealDay(day5);
        ForgeVaultV2.PerformanceReport memory r = _report(4, day4, 0, 0, 0);
        r.principal = 90_000e6;
        r.periodDays = 1;
        _submit(vault, r);
        uint256 owed = vault.couponArrears(0);
        r = _report(5, day5, 0, 0, 0);
        r.periodDays = 1;
        _submit(vault, r);
        assertEq(vault.couponArrears(0), owed, "written down or not, nothing is out");
    }

    function test_returningCapitalAroundAReportCannotEraseItsCoupons() public {
        DodgingOriginator atk = new DodgingOriginator();
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.originator = address(atk);
        vault = _poolFromAnotherFactoryWith(p);
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(address(atk));
        vault.drawdown(100_000e6);

        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        atk.run(vault, usd, r, proofs, sig);
        assertEq(vault.deployed(), 100_000e6);
        assertEq(vault.couponArrears(0), _coupon(75_000e6, 600));
        assertEq(vault.couponArrears(1), _coupon(17_500e6, 1100));
    }

    // ---------------------------------------------------------------- recoveries

    function test_recoveryRestoresNavSeniorFirstAndAllOfItReachesThePool() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        uint256 before = usd.balanceOf(originator);
        _submit(vault, _report(2, DAY2, 0, 0, 10_000e6));
        assertEq(before - usd.balanceOf(originator), 10_000e6, "the payer keeps nothing");
        assertEq(vault.trancheNav(1), 17_500e6);
        assertEq(vault.trancheNav(2), 7_500e6);
        assertEq(vault.idleCash(), 10_000e6);
        assertEq(vault.totalRestored(), 10_000e6);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "restored whole, no longer Defaulted");
    }

    function test_recoveryAboveWriteDownsIsIncome() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 1_000e6, 0));
        _realize();
        _submit(vault, _report(2, DAY2, 0, 0, 5_000e6));
        assertEq(vault.trancheNav(2), 7_500e6);
        assertEq(vault.totalDistributed(), 4_000e6);
    }

    function test_recoveryAfterAFullWriteOffStillReachesThePool() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 100_000e6, 0));
        _realize();
        assertEq(vault.totalNav(), 0);
        _submit(vault, _report(2, DAY2, 0, 0, 50_000e6));
        assertEq(vault.trancheNav(0), 50_000e6, "senior first");
        assertEq(vault.trancheNav(1), 0);
        assertEq(vault.idleCash(), 50_000e6);
        assertEq(_exit(alice, 0), 50_000e6);
    }

    function test_writeDownsLeaveWithWhoeverLeaves() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 10_500e6);
        _deposit(dave, 1, 7_000e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 1_000_000e6);
        _submit(vault, _report(1, DAY1, 0, 100_000e6, 0));
        _realize();
        _submit(vault, _report(2, DAY2, 0, 0, 75_000e6 + 3_500e6)); // senior whole, mezz at 3,500
        assertEq(vault.trancheNav(0), 75_000e6);
        vm.prank(alice);
        vault.withdraw(0, 75_000e6);
        vm.prank(bob);
        assertEq(vault.withdraw(1, 10_500e6), 2_100e6);
        // 14,000 still written down, 40% of it dave's: 5,600.
        assertEq(vault.writtenDown(1), 5_600e6);
    }

    // ---------------------------------------------------------------- figures are the pool's own

    function test_returningCapitalAroundAReportCannotEraseItsLoss() public {
        DodgingOriginator atk = new DodgingOriginator();
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.originator = address(atk);
        vault = _poolFromAnotherFactoryWith(p);
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(address(atk));
        vault.drawdown(100_000e6);

        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 20_000e6, 50_000e6, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDeployed.selector, 0));
        atk.run(vault, usd, r, proofs, sig);
    }

    function _poolFromAnotherFactoryWith(ForgeFactoryV2.CreatePoolParams memory p) internal returns (ForgeVaultV2 v) {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 60);
        f.setSealApproved(address(seal), true);
        v = ForgeVaultV2(f.createPool(p, _proofs(DAY0)));
        vm.stopPrank();
    }

    function test_capitalCannotBeReturnedWhileALossIsPending() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 50_000e6, 0));
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Impaired));
        vault.returnCapital(100_000e6);
    }

    function test_interestIsPaidAfterCapitalIsBack() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        _submit(vault, _report(1, DAY1, 2_000e6, 0, 0));
        assertEq(vault.totalDistributed(), 2_000e6);
    }

    function test_paydownDoesNotShrinkLaterFigures() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        uint256 before = usd.balanceOf(originator);
        _submit(vault, _report(1, DAY1, 5_000e6, 20_000e6, 0));
        assertEq(_pending(), 20_000e6);
        assertEq(before - usd.balanceOf(originator), 5_000e6, "held for equity or credited, all of it reaches the pool");
    }

    // ---------------------------------------------------------------- subordination in a default

    function test_inADefaultMezzCannotLeaveAheadOfSenior() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(60_000e6);
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.withdrawable(1), 0);
        assertEq(vault.withdrawable(2), 0);
        assertEq(vault.withdrawable(0), 60_000e6);
        uint256 shares = vault.sharesOf(1, bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverWithdrawable.selector, 0));
        vault.withdraw(1, shares);
        assertEq(_exit(alice, 0), 60_000e6);
        assertEq(vault.idleCash(), 0, "sequential: senior takes the 60,000");
    }

    function test_inADefaultMezzTakesTheCashAboveSeniorsNav() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(90_000e6);
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0));
        _realize();
        assertEq(vault.withdrawable(1), 15_000e6, "the idle cash above senior's NAV");
        assertEq(vault.withdrawable(2), 0);
    }

    // ---------------------------------------------------------------- equity during a loss

    function test_equityIsNotPaidWhileALossIsPendingAndItsSpreadCoversMezzFirst() public {
        _fundAndDraw();
        uint256 periodBps = uint256(30) * 10_000 / 365;
        uint256 coupons = uint256(75_000e6) * 600 * periodBps / 1e8 + uint256(17_500e6) * 1100 * periodBps / 1e8;
        _submit(vault, _report(1, DAY1, 5_000e6, 10_000e6, 0));
        assertEq(vault.residualHeld(), 5_000e6 - coupons);
        vm.prank(carol);
        assertEq(vault.claimYield(2), 0, "no cash for equity during the freeze");
        _realize();
        assertEq(vault.residualHeld(), 0);
        assertEq(vault.trancheNav(1), 17_500e6, "mezz is whole");
        assertEq(vault.trancheNav(2), 5_000e6 - coupons - 2_500e6, "equity is restored with what is left");
    }

    function test_spreadHeldDuringAVetoedLossGoesToEquity() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 5_000e6, 10_000e6, 0));
        uint256 held = vault.residualHeld();
        uint256 vetoId6 = vault.lossId();
        vm.prank(guardian);
        vault.vetoLoss(vetoId6);
        assertApproxEqAbs(vault.claimableYield(2, carol), held, 1);
        assertEq(vault.trancheNav(2), 7_500e6);
    }

    // ---------------------------------------------------------------- report validity

    function test_aSignedReportExpires() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 50_000e6, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.warp(r.validUntil + 1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.ReportExpired.selector, r.validUntil));
        vault.submitReport(r, proofs, sig);
    }

    function test_thePublisherCanCancelAReportItSigned() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory wrong = _report(1, DAY1, 0, 0, 0);
        bytes memory sig = _sign(vault, wrong, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        bytes32 digest = vault.reportDigest(wrong);
        vm.expectRevert(ForgeVaultV2.NotPublisher.selector);
        vault.cancelReport(digest);
        vm.prank(publisher);
        vault.cancelReport(digest);
        vm.expectRevert(ForgeVaultV2.ReportIsCancelled.selector);
        vault.submitReport(wrong, proofs, sig);
    }

    function test_juniorStaysBehindDelinquentExposureItWouldAbsorb() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        assertEq(vault.withdrawable(2), 3_750e6, "half of equity is free with half the capital back");
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.delinquent = 50_000e6; // everything still out is past due
        _submit(vault, r);
        assertEq(vault.withdrawable(2), 0, "equity absorbs first, so all of it stays");
        assertEq(vault.withdrawable(1), 0, "and so does mezz");
        assertEq(vault.withdrawable(0), 37_500e6, "senior keeps its ordinary limit");
    }

    function test_delinquencyDoesNotHoldAnyoneOnceCapitalIsBack() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.delinquent = 100_000e6;
        _submit(vault, r);
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        assertEq(vault.withdrawable(2), 7_500e6);
    }

    function test_inADefaultOneUnitOfSeniorDoesNotLockJuniors() public {
        _deposit(alice, 0, 75_000e6 - 1);
        _deposit(dave, 0, 1);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 1_000_000e6);
        vm.prank(originator);
        vault.returnCapital(90_000e6);
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0));
        _realize();
        vm.prank(alice);
        vault.withdraw(0, 75_000e6 - 1);
        assertEq(vault.trancheNav(0), 1);
        assertEq(vault.withdrawable(1), 15_000e6, "only dave's one unit stays ahead");
    }

    // ---------------------------------------------------------------- a loss behind a pending loss

    function test_aLossReportedDuringAFreezeFreezesThePoolWhenTheFirstEnds() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        _submit(vault, _report(1, DAY1, 0, 100e6, 0));
        _submit(vault, _report(2, DAY2, 0, 49_900e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired), "no gap to leave through");
        assertEq(_pending(), 49_900e6);
        assertEq(vault.withdrawable(0), 0);
    }

    function test_aVetoLeavesTheLossBehindItFrozen() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 1_000e6, 0));
        _submit(vault, _report(2, DAY2, 0, 5_000e6, 0));
        uint256 vetoId7 = vault.lossId();
        vm.prank(guardian);
        vault.vetoLoss(vetoId7);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        assertEq(_pending(), 5_000e6);
    }

    function test_equitysCashWaitsThroughASecondLoss() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 1_000e6, 0));
        _submit(vault, _report(2, DAY2, 5_000e6, 50_000e6, 0));
        uint256 held = vault.residualHeld();
        assertGt(held, 1_000e6);
        _realize();
        assertEq(vault.residualHeld(), held - 1_000e6, "restored equity's 1,000 and kept the rest");
        vm.prank(carol);
        assertEq(vault.claimYield(2), 0);
    }

    // ---------------------------------------------------------------- recoveries during a loss

    function _lossThenRecovery(bool insideTheFreeze) internal {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 1000, 60);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 hours), _proofs(DAY0)));
        vm.stopPrank();
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 50_000e6, 0));
        if (insideTheFreeze) _submit(vault, _report(2, DAY2, 0, 0, 30_000e6));
        _realize();
        if (!insideTheFreeze) _submit(vault, _report(2, DAY2, 0, 0, 30_000e6));
    }

    function test_aRecoveryHasTheSameResultEitherSideOfTheTimelock() public {
        uint256 snap = vm.snapshotState();
        _lossThenRecovery(false);
        (uint256 s, uint256 m, uint256 e) = (vault.trancheNav(0), vault.trancheNav(1), vault.trancheNav(2));
        uint256 idle = vault.idleCash();
        assertEq(vault.feesAccrued(), 0);
        vm.revertToState(snap);
        _lossThenRecovery(true);
        assertEq(vault.trancheNav(0), s);
        assertEq(vault.trancheNav(1), m);
        assertEq(vault.trancheNav(2), e);
        assertEq(vault.idleCash(), idle);
        assertEq(vault.feesAccrued(), 0, "no fee on recovered capital");
    }

    function test_aRecoveryCancelsAGatheredLoss() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 90e6, 0));
        _submit(vault, _report(2, DAY2, 0, 0, 90e6));
        assertEq(vault.gatheredLoss(), 0);
        assertEq(vault.deployed(), 100_000e6 - 90e6);
        assertEq(vault.idleCash(), 90e6);
        assertEq(vault.totalNav(), 100_000e6);
    }

    function test_aFullRecoveryEndsAPendingLoss() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 5_000e6, 10_000e6, 0));
        uint256 held = vault.residualHeld();
        _submit(vault, _report(2, DAY2, 0, 0, 10_000e6));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(_pending(), 0);
        assertEq(vault.residualHeld(), 0);
        // The held cash pays this report's coupons before equity (Immunefi 108793).
        uint256 coupons = _coupon(75_000e6, 600) + _coupon(17_500e6, 1100);
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
        assertApproxEqAbs(vault.claimableYield(2, carol), held - coupons, 1);
    }

    function test_aDefaultAndARecoveryInOneReportBringInTheCash() public {
        _fundAndDraw();
        uint256 before = usd.balanceOf(originator);
        _submit(vault, _report(1, DAY1, 0, 40_000e6, 40_000e6));
        assertEq(before - usd.balanceOf(originator), 40_000e6);
        assertEq(vault.deployed(), 60_000e6);
        assertEq(vault.idleCash(), 40_000e6);
        assertEq(vault.totalNav(), 100_000e6);
        assertEq(_pending(), 0);
    }

    // ---------------------------------------------------------------- smaller rules

    function test_onlyTheOriginatorReturnsCapital() public {
        _fundAndDraw();
        _fund(dave, 1);
        vm.prank(dave);
        vm.expectRevert(ForgeVaultV2.NotOriginator.selector);
        vault.returnCapital(1);
    }

    function test_aFutureSealDayIsRefused() public {
        uint32 far = 29_991_231;
        _sealDay(far);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.sealDay = far;
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(far);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.FutureDay.selector, far));
        _create(p, proofs);
    }

    function test_aFactoryCannotAllowAZeroTimelock() public {
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.BadTimelock.selector, uint64(0)));
        new ForgeFactoryV2(address(usd), guardian, treasury, 0, 0);
    }

    function test_aWrittenOffPoolCannotCloseSoRecoveriesCanStillLand() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 100_000e6, 0));
        _realize();
        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.WriteDownsOutstanding.selector);
        vault.close();
        _submit(vault, _report(2, DAY2, 0, 0, 100_000e6));
        assertEq(vault.totalNav(), 100_000e6);
        _submit(vault, _report(3, DAY3, 10_000e6, 0, 0)); // the coupons missed while it was written off
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    function _couponsUnpaidAndCapitalBack() internal {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.principal = 100_000e6;
        _submit(vault, r);
        assertEq(vault.deployed(), 0);
        assertGt(vault.couponArrears(0), 0);
        assertGt(vault.couponArrears(1), 0);
    }

    function test_aPoolCannotCloseWhileCouponsAreOwed() public {
        _couponsUnpaidAndCapitalBack();
        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.CouponsOwed.selector);
        vault.close();
        _submit(vault, _report(2, DAY2, 10_000e6, 0, 0));
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    function test_onceTheLastHolderLeavesNoCouponsAreOwedAndThePoolCloses() public {
        _couponsUnpaidAndCapitalBack();
        _exit(alice, 0);
        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.CouponsOwed.selector);
        vault.close();
        _exit(bob, 1);
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    function test_aWipedOutHolderCanLeaveSoThePoolIsNotStuck() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 0, 0));
        _submit(vault, _report(2, DAY2, 0, 100_000e6, 0));
        _realize();
        assertEq(vault.totalNav(), 0);
        assertGt(vault.couponArrears(0), 0);
        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.WriteDownsOutstanding.selector);
        vault.close();

        assertEq(_exit(alice, 0), 0);
        assertEq(_exit(bob, 1), 0);
        assertEq(_exit(carol, 2), 0);
        for (uint8 t = 0; t < 3; ++t) {
            assertEq(vault.totalShares(t), 0);
            assertEq(vault.couponArrears(t), 0);
            assertEq(vault.writtenDown(t), 0);
        }
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    // ---------------------------------------------------------------- freezes

    function test_aLossBelowTheFloorGathersWithoutAFreeze() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 1, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(vault.gatheredLoss(), 1);
        _submit(vault, _report(2, DAY2, 0, 100e6, 0)); // 0.1% of 100,000 is the floor
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        assertEq(_pending(), 100e6 + 1, "what gathered is queued with it");
    }

    function test_aGatheredLossClaimsItsCapital() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 50e6, 0));
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDeployed.selector, 100_000e6));
        vault.returnCapital(100_000e6);
        vm.prank(originator);
        vault.returnCapital(100_000e6 - 50e6);
        assertEq(vault.deployed(), 50e6);
    }

    function test_aFarFutureDayIsRefused() public {
        _fundAndDraw();
        uint32 farFuture = 29_991_231;
        _sealDay(farFuture);
        ForgeVaultV2.PerformanceReport memory r = _report(1, farFuture, 0, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(farFuture);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.FutureDay.selector, farFuture));
        vault.submitReport(r, proofs, sig);
    }

    function test_periodDaysCannotExceedTheDaysSinceTheLastReport() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.periodDays = 31; // DAY0 to DAY1 is 30 days
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, 31));
        vault.submitReport(r, proofs, sig);
    }

    function test_theVetoEndsWithTheTimelock() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 25_000e6, 0));
        (,, uint64 executeAfter) = vault.pendingLoss();
        vm.warp(executeAfter);
        uint256 vetoId8 = vault.lossId();
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.VetoExpired.selector, executeAfter));
        vault.vetoLoss(vetoId8);
        vault.realizeLoss();
        assertEq(vault.totalLossRealized(), 25_000e6);
    }

    // ---------------------------------------------------------------- who creates a pool, of which loans

    function test_aStrangerWithAProofFileCannotCreateAPool() public {
        address stranger = makeAddr("stranger");
        ForgeVaultV2.LoanProof[] memory all = _proofs(DAY0);
        ForgeVaultV2.LoanProof[] memory one = new ForgeVaultV2.LoanProof[](1);
        one[0] = all[0];
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 60);
        p.originator = stranger;
        vm.prank(stranger);
        vm.expectRevert(ForgeFactoryV2.NotPoolCreator.selector);
        factory.createPool(p, one);
    }

    function test_theTenantsPublisherCanCreateAPool() public {
        vm.warp(NOW);
        ForgeVaultV2.LoanProof[] memory all = _proofs(DAY1);
        ForgeVaultV2.LoanProof[] memory none = new ForgeVaultV2.LoanProof[](0);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 60);
        p.sealDay = DAY1;
        assertGt(all.length, 0);
        vm.prank(publisher);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadLoanCount.selector, 0));
        factory.createPool(p, none); // past the creator check, stopped by the empty tape
    }

    function test_aLoanBacksOnePool() public {
        vm.warp(NOW);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1); // the same loans, on a later day
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.sealDay = DAY1;
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.LoanAlreadyInPool.selector, 0, address(vault)));
        _create(p, proofs);
    }

    // ---------------------------------------------------------------- reports are about the pool's loans

    function test_aReportCitingOtherLoansIsRefused() public {
        _fundAndDraw();
        uint256[6] memory ids = [uint256(1), 2, 3, 106, 107, 108];
        bytes32[] memory leaves = new bytes32[](6);
        for (uint256 i = 0; i < 6; ++i) {
            leaves[i] = _leaf(_salt(ids[i], DAY1), _recordHash(ids[i], DAY1), DAY1);
        }
        bytes32[] memory sorted = MerkleTestLib.sortAsc(leaves);
        ForgeVaultV2.LoanProof[] memory proofs = new ForgeVaultV2.LoanProof[](6);
        for (uint256 k = 0; k < 6; ++k) {
            for (uint256 i = 0; i < 6; ++i) {
                if (leaves[i] != sorted[k]) continue;
                proofs[k].salt = _salt(ids[i], DAY1);
                proofs[k].recordHash = _recordHash(ids[i], DAY1);
                proofs[k].proof = MerkleTestLib.proof(books[DAY1].tree, _indexOf(books[DAY1].sortedLeaves, sorted[k]));
            }
        }
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        r.loansRoot = MerkleTestLib.root(leaves);
        bytes memory sig = _sign(vault, r, publisherPk);
        vm.expectPartialRevert(ForgeVaultV2.NotTapeLoans.selector);
        vault.submitReport(r, proofs, sig);
    }

    // ---------------------------------------------------------------- a real stablecoin

    function _stablePool(MockStablecoin stable, uint16 feeBps) internal returns (ForgeVaultV2 v) {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(stable), guardian, treasury, feeBps, 60);
        f.setSealApproved(address(seal), true);
        v = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 hours), _proofs(DAY0)));
        vm.stopPrank();
    }

    function _stableDeposit(MockStablecoin stable, ForgeVaultV2 v, address who, uint8 t, uint256 amt) internal {
        stable.mint(who, amt);
        vm.startPrank(who);
        stable.approve(address(v), type(uint256).max);
        v.deposit(t, amt);
        vm.stopPrank();
    }

    function _stableFunded(MockStablecoin stable, ForgeVaultV2 v) internal {
        _stableDeposit(stable, v, alice, 0, 75_000e6);
        _stableDeposit(stable, v, bob, 1, 17_500e6);
        _stableDeposit(stable, v, carol, 2, 7_500e6);
        vm.prank(originator);
        v.drawdown(50_000e6);
        stable.mint(originator, 1_000_000e6);
        vm.prank(originator);
        stable.approve(address(v), type(uint256).max);
    }

    function test_aBlocklistedTreasuryDoesNotStopReports() public {
        MockStablecoin stable = new MockStablecoin();
        ForgeVaultV2 v = _stablePool(stable, 100);
        _stableFunded(stable, v);
        stable.setBlocked(treasury, true);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 10_000e6, 0);
        bytes memory sig = _sign(v, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        v.submitReport(r, proofs, sig);
        assertEq(uint8(v.status()), uint8(ForgeVaultV2.Status.Impaired), "the loss lands");
        assertEq(v.feesAccrued(), 20e6);
        vm.expectRevert(abi.encodeWithSelector(MockStablecoin.Blocked.selector, treasury));
        v.collectFees();
        stable.setBlocked(treasury, false);
        v.collectFees();
        assertEq(stable.balanceOf(treasury), 20e6);
    }

    function test_aTokenThatTakesAFeeIsRefused() public {
        MockStablecoin stable = new MockStablecoin();
        ForgeVaultV2 v = _stablePool(stable, 0);
        stable.setFeeBps(10);
        stable.mint(alice, 75_000e6);
        vm.startPrank(alice);
        stable.approve(address(v), type(uint256).max);
        vm.expectPartialRevert(ForgeVaultV2.TokenTookAFee.selector);
        v.deposit(0, 75_000e6);
        vm.stopPrank();
    }

    function test_aBlocklistedInvestorOnlyHurtsThemselves() public {
        MockStablecoin stable = new MockStablecoin();
        ForgeVaultV2 v = _stablePool(stable, 0);
        _stableFunded(stable, v);
        stable.setBlocked(bob, true);
        uint256 bobShares = v.maxWithdrawShares(1, bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MockStablecoin.Blocked.selector, bob));
        v.withdraw(1, bobShares);
        uint256 aliceShares = v.maxWithdrawShares(0, alice);
        vm.prank(alice);
        v.withdraw(0, aliceShares);
        assertEq(v.totalNav(), v.idleCash() + v.deployed());
    }

    // ---------------------------------------------------------------- the co-signature, against the real seal

    bytes32 internal constant LENDER = keccak256("lender");
    uint32 internal constant SEAL_DAY = 20_260_801;
    uint32 internal constant REPORT_DAY = 20_260_831;

    function _oneLoan(PortfolioSeal ps, uint32 day) internal pure returns (ForgeVaultV2.LoanProof[] memory p, bytes32 leaf) {
        p = new ForgeVaultV2.LoanProof[](1);
        p[0].salt = keccak256("the loan");
        p[0].recordHash = keccak256(abi.encode("record", day));
        leaf = ps.leaf(LENDER, day, p[0].salt, p[0].recordHash);
    }

    function _publishOne(PortfolioSeal ps, uint32 day, bytes32 root) internal {
        vm.prank(publisher);
        ps.publish(LENDER, day, root, bytes32(0), keccak256("figures"), keccak256("code"), 1, 0);
    }

    function test_aCoSignatureStandsAfterTheInstitutionKeyRotates() public {
        address oldKey = makeAddr("oldInstitution");
        PortfolioSeal ps = new PortfolioSeal(owner);
        vm.prank(owner);
        ps.setTenant(LENDER, publisher, oldKey);
        vm.prank(owner);
        factory.setSealApproved(address(ps), true);
        (ForgeVaultV2.LoanProof[] memory p0, bytes32 l0) = _oneLoan(ps, SEAL_DAY);
        _publishOne(ps, SEAL_DAY, l0);
        uint32 seq1 = uint32(ps.sealCount(LENDER, SEAL_DAY) - 1);
        bytes32 hash1 = ps.sealHash(LENDER, SEAL_DAY, seq1);
        vm.prank(oldKey);
        ps.confirm(LENDER, SEAL_DAY, seq1, hash1);
        vm.prank(owner);
        ps.setTenant(LENDER, publisher, makeAddr("newInstitution"));
        ForgeFactoryV2.CreatePoolParams memory params = _params(alloc, apr, 1 hours);
        params.seal = address(ps);
        params.tenant = LENDER;
        params.sealDay = SEAL_DAY;
        assertTrue(_create(params, p0) != address(0));
    }

    function test_aPoolCountsOnlyASealItsInstitutionCoSigned() public {
        address institution = makeAddr("institution");
        PortfolioSeal ps = new PortfolioSeal(owner);
        vm.prank(owner);
        ps.setTenant(LENDER, publisher, institution);
        vm.prank(owner);
        factory.setSealApproved(address(ps), true);

        (ForgeVaultV2.LoanProof[] memory p0, bytes32 l0) = _oneLoan(ps, SEAL_DAY);
        _publishOne(ps, SEAL_DAY, l0);
        ForgeFactoryV2.CreatePoolParams memory params = _params(alloc, apr, 1 hours);
        params.seal = address(ps);
        params.tenant = LENDER;
        params.sealDay = SEAL_DAY;
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.SealNotConfirmed.selector, SEAL_DAY));
        _create(params, p0);

        uint32 seq2 = uint32(ps.sealCount(LENDER, SEAL_DAY) - 1);
        bytes32 hash2 = ps.sealHash(LENDER, SEAL_DAY, seq2);
        vm.prank(institution);
        ps.confirm(LENDER, SEAL_DAY, seq2, hash2);
        vault = ForgeVaultV2(_create(params, p0));
        _fundAndDraw();

        (ForgeVaultV2.LoanProof[] memory p1, bytes32 l1) = _oneLoan(ps, REPORT_DAY);
        _publishOne(ps, REPORT_DAY, l1);
        ForgeVaultV2.PerformanceReport memory r = _report(1, REPORT_DAY, 0, 0, 0);
        r.loanCount = 1;
        r.loansRoot = l1;
        bytes memory sig = _sign(vault, r, publisherPk);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.SealNotConfirmed.selector, REPORT_DAY));
        vault.submitReport(r, p1, sig);

        uint32 seq3 = uint32(ps.sealCount(LENDER, REPORT_DAY) - 1);
        bytes32 hash3 = ps.sealHash(LENDER, REPORT_DAY, seq3);
        vm.prank(institution);
        ps.confirm(LENDER, REPORT_DAY, seq3, hash3);
        vault.submitReport(r, p1, sig);
        assertEq(vault.lastPeriod(), 1);
    }

    // ---------------------------------------------------------------- the third review

    function test_aPoolCannotCloseBeforeItsLastPeriodIsReported() public {
        _fundAndDraw();
        vm.startPrank(originator);
        vault.returnCapital(100_000e6);
        vm.expectRevert(ForgeVaultV2.CouponsOwed.selector);
        vault.close();
        vm.stopPrank();
        _submit(vault, _report(1, DAY1, 10_000e6, 0, 0));
        assertEq(vault.peakDeployed(), 0);
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    function test_aPoolWithNoHoldersLeftClosesWithoutAReport() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        _exit(alice, 0);
        _exit(bob, 1);
        _exit(carol, 2);
        assertGt(vault.peakDeployed(), 0);
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
    }

    function _defaultWithEquityWiped() internal {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
    }

    function test_aWipedOutEquityLeavingDoesNotLiftTheDefault() public {
        _defaultWithEquityWiped();
        assertEq(_exit(carol, 2), 0);
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted), "capital is out with no first loss");
        assertEq(vault.withdrawable(1), 0, "mezz still waits behind senior");
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Defaulted));
        vault.drawdown(1);
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        uint256 out = vault.deployed();
        vm.prank(originator);
        vault.returnCapital(out);
        _sealDay(DAY3 + 1);
        ForgeVaultV2.PerformanceReport memory r = _report(4, DAY3 + 1, 0, 0, 0);
        r.periodDays = 1;
        _submit(vault, r);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "nothing is out, so the default ends");
        assertEq(vault.withdrawable(1), vault.trancheNav(1));
    }

    function _heldCashAndArrears() internal returns (uint256 held, uint256 seniorOwed, uint256 mezzOwed) {
        vault = _poolFromAnotherFactoryWith(_params(alloc, apr, 7 days));
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 5_000e6, 1_000e6, 0));
        held = vault.residualHeld();
        _submit(vault, _report(2, DAY2, 0, 0, 0)); // nothing collected, inside the freeze
        seniorOwed = vault.couponArrears(0);
        mezzOwed = vault.couponArrears(1);
        assertGt(seniorOwed, 0);
        assertGt(mezzOwed, 0);
        assertGt(held, seniorOwed + mezzOwed);
    }

    function test_heldCashPaysSeniorAndMezzArrearsBeforeEquityWhenALossIsRealized() public {
        (uint256 held, uint256 seniorOwed, uint256 mezzOwed) = _heldCashAndArrears();
        uint256 senior = vault.claimableYield(0, alice);
        uint256 mezz = vault.claimableYield(1, bob);
        vm.warp(block.timestamp + 7 days);
        vault.realizeLoss();
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
        assertApproxEqAbs(vault.claimableYield(0, alice) - senior, seniorOwed, 2);
        assertApproxEqAbs(vault.claimableYield(1, bob) - mezz, mezzOwed, 2);
        assertEq(vault.writtenDown(2), 0, "the loss is repaid next");
        assertApproxEqAbs(vault.claimableYield(2, carol), held - seniorOwed - mezzOwed - 1_000e6, 2);
        assertEq(vault.residualHeld(), 0);
    }

    function test_heldCashPaysSeniorAndMezzArrearsBeforeEquityWhenALossIsVetoed() public {
        (uint256 held, uint256 seniorOwed, uint256 mezzOwed) = _heldCashAndArrears();
        uint256 vetoId9 = vault.lossId();
        vm.prank(guardian);
        vault.vetoLoss(vetoId9);
        assertEq(vault.couponArrears(0) + vault.couponArrears(1), 0);
        assertApproxEqAbs(vault.claimableYield(2, carol), held - seniorOwed - mezzOwed, 2);
    }

    function _pendingLossWithNoEquityHolders() internal returns (uint32 day4) {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        assertEq(_exit(carol, 2), 0);
        _submit(vault, _report(2, DAY2, 10_000e6, 0, 0));
        _submit(vault, _report(3, DAY3, 0, 5_000e6, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        day4 = DAY3 + 1;
        _sealDay(day4);
    }

    function test_withNoEquityHoldersSurplusRepaysALossWhicheverSideOfTheFreezeItLands() public {
        ForgeVaultV2.PerformanceReport memory income = _report(4, _pendingLossWithNoEquityHolders(), 5_000e6, 0, 0);
        income.periodDays = 1;
        uint256 snap = vm.snapshotState();

        _realize();
        uint256 before = usd.balanceOf(originator);
        _submit(vault, income);
        assertEq(before - usd.balanceOf(originator), 5_000e6);
        uint256 afterTheFreeze = vault.writtenDown(1);
        vm.revertToState(snap);

        before = usd.balanceOf(originator);
        _submit(vault, income);
        assertEq(before - usd.balanceOf(originator), 5_000e6, "nothing stays with the submitter");
        _realize();
        assertApproxEqAbs(vault.writtenDown(1), afterTheFreeze, 5e6, "the coupon on a NAV not yet written down differs");
        assertEq(vault.residualHeld(), 0);
    }

    function test_withNoEquityHoldersWhatIsLeftAfterTheLossStaysWithTheSubmitter() public {
        ForgeVaultV2.PerformanceReport memory income = _report(4, _pendingLossWithNoEquityHolders(), 20_000e6, 0, 0);
        income.periodDays = 1;
        uint256 before = usd.balanceOf(originator);
        _submit(vault, income);
        uint256 paid = before - usd.balanceOf(originator);
        assertGt(paid, 5_000e6);
        assertLt(paid, 20_000e6);
        assertEq(vault.gatheredLoss(), 0);
        assertTrue(vault.status() != ForgeVaultV2.Status.Impaired);
    }

    function test_capitalOutFallsToTheTranchesThatStillCoverIt() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(60_000e6);
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        assertEq(_exit(alice, 0), 60_000e6);
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        uint256 senior = vault.couponArrears(0);
        uint256 mezz = vault.couponArrears(1);
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        assertEq(vault.deployed(), 32_500e6);
        assertEq(vault.idleCash(), 0);
        assertEq(vault.couponArrears(0) - senior, _coupon(15_000e6, 600));
        assertEq(vault.couponArrears(1) - mezz, _coupon(17_500e6, 1100), "all of mezz's NAV is out");
    }

    function test_capitalReturnedOverADelinquencyCannotBeRedrawnBeforeTheNextReport() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 25_000e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        r.delinquent = 100_000e6;
        _submit(vault, r);
        assertEq(vault.withdrawable(2), 0);

        vm.prank(originator);
        vault.returnCapital(100_000e6);
        vm.prank(carol);
        vault.withdraw(2, 17_500e6);
        assertEq(vault.drawable(), 0, "the delinquency is still on record");
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDrawable.selector, 0));
        vault.drawdown(100_000e6);

        _submit(vault, _report(2, DAY2, 2_000e6, 0, 0)); // the publisher's next figures: nothing delinquent
        vm.prank(originator);
        vault.drawdown(100_000e6);
        assertEq(vault.deployed(), 100_000e6);
    }

    function test_withNoDelinquencyCapitalReturnedCanBeRedrawn() public {
        _fundAndDraw();
        vm.startPrank(originator);
        vault.returnCapital(40_000e6);
        vault.drawdown(40_000e6);
        vm.stopPrank();
        assertEq(vault.deployed(), 100_000e6);
    }

    function test_theSealRefusesDaysThatDoNotExist() public {
        PortfolioSeal ps = new PortfolioSeal(owner);
        bytes32 t = keccak256("lender");
        vm.prank(owner);
        ps.setTenant(t, publisher, address(0));
        uint32[6] memory bad = [uint32(20_260_231), 20_260_230, 20_270_229, 20_260_431, 21_000_229, 20_260_931];
        for (uint256 i = 0; i < bad.length; ++i) {
            vm.prank(publisher);
            vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.BadDay.selector, bad[i]));
            ps.publish(t, bad[i], keccak256("b"), bytes32(0), keccak256("f"), keccak256("c"), 1, 0);
        }
        uint32[5] memory good = [uint32(20_260_228), 20_280_229, 24_000_229, 20_260_430, 20_261_231];
        for (uint256 i = 0; i < good.length; ++i) {
            vm.prank(publisher);
            ps.publish(t, good[i], keccak256("b"), bytes32(0), keccak256("f"), keccak256("c"), 1, 0);
        }
    }

    /// @dev A deliberate term, not a defect: a leaver ends their claim, so a later recovery runs the waterfall.
    function test_aLeaversForfeitedWriteDownRunsDownTheWaterfall() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        _submit(vault, _report(1, DAY1, 0, 50_000e6, 0));
        _realize();
        assertEq(_exit(alice, 0), 50_000e6);
        assertEq(vault.writtenDown(0), 0, "the claim left with her");
        _submit(vault, _report(2, DAY2, 0, 0, 50_000e6));
        assertEq(vault.writtenDown(1) + vault.writtenDown(2), 0);
        assertGt(vault.claimableYield(2, carol), 20_000e6, "equity is what remains");
    }

    function test_aWipedOutHolderTheTokenBlocksCanStillLeave() public {
        MockStablecoin m = new MockStablecoin();
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(m), guardian, treasury, 0, 60);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 hours), _proofs(DAY0)));
        vm.stopPrank();
        address[3] memory who = [alice, bob, carol];
        uint256[3] memory amt = [uint256(75_000e6), 17_500e6, 7_500e6];
        for (uint8 t = 0; t < 3; ++t) {
            m.mint(who[t], amt[t]);
            vm.startPrank(who[t]);
            m.approve(address(vault), amt[t]);
            vault.deposit(t, amt[t]);
            vm.stopPrank();
        }
        vm.prank(originator);
        vault.drawdown(100_000e6);
        vm.prank(originator);
        m.approve(address(vault), type(uint256).max);
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        m.setBlocked(carol, true);
        vm.prank(carol);
        assertEq(vault.withdraw(2, 7_500e6), 0);
        assertEq(vault.writtenDown(2), 0);
    }

    function test_maxWithdrawSharesIsZeroDuringAFreeze() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        _submit(vault, _report(2, DAY2, 0, 5_000e6, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        assertEq(vault.trancheNav(2), 0);
        assertEq(vault.maxWithdrawShares(2, carol), 0);
    }

    function test_onlyTheFactoryBindsAPoolsTapeAndOnlyOnce() public {
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY0);
        assertTrue(vault.tapeRoot() != bytes32(0));
        vm.expectRevert(ForgeVaultV2.TapeNotBindable.selector);
        vault.bindTape(proofs);
        vm.prank(address(factory));
        vm.expectRevert(ForgeVaultV2.TapeNotBindable.selector);
        vault.bindTape(proofs);

        ForgeVaultV2.Config memory c = ForgeVaultV2.Config({
            factory: address(factory),
            originator: originator,
            guardian: guardian,
            treasury: treasury,
            asset: address(usd),
            seal: address(seal),
            tenant: TENANT,
            sealDay: DAY0,
            capacity: 1_000e6,
            allocationBps: alloc,
            aprBps: apr,
            lossTimelock: 1 hours,
            protocolFeeBps: 0
        });
        ForgeVaultV2 unbound = new ForgeVaultV2(c);
        vm.expectRevert(ForgeVaultV2.TapeNotBindable.selector);
        unbound.bindTape(proofs);
        assertEq(unbound.loanCount(), 0);
    }

    // ---------------------------------------------------------------- the fourth review

    function _wipedEquityKeepingOneShare() internal {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 7_500e6, 0));
        _realize();
        vm.prank(carol);
        assertEq(vault.withdraw(2, 7_500e6 - 1), 0);
    }

    function test_aUnitOfEquityDoesNotLiftTheDefault() public {
        _defaultWithEquityWiped();
        vm.prank(carol);
        vault.withdraw(2, 7_500e6 - 1);
        _submit(vault, _report(2, DAY2, 0, 0, 1));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted), "one unit is no first loss");
        assertEq(vault.withdrawable(1), 0, "mezz still waits behind senior");
    }

    function test_aRecoveryRebuildsEquitysCushionBeforeItPaysEquityCash() public {
        _wipedEquityKeepingOneShare();
        _submit(vault, _report(2, DAY2, 0, 0, 7_500e6));
        assertEq(vault.claimableYield(2, carol), 0, "no cash while capital is out over a thin cushion");
        uint256 cushion = vault.trancheNav(2);
        assertGt(cushion, 6_000e6);
        assertEq(vault.totalNav(), vault.idleCash() + vault.deployed(), "the rebuilt NAV is cash in the pool");
        assertEq(usd.balanceOf(address(vault)), vault.idleCash() + vault.yieldReserved() + vault.feesAccrued());
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted), "still under its allocation of 92,500");
        assertEq(vault.withdrawable(2), 0);
        _submit(vault, _report(3, DAY3, 0, 7_500e6, 0));
        _realize();
        assertEq(vault.trancheNav(2), 0);
        assertEq(vault.trancheNav(1), 17_500e6 + cushion - 7_500e6, "the rebuilt cushion takes the loss first");
    }

    function test_onlyWhatIsAboveEquitysAllocationIsPaidAsCash() public {
        _wipedEquityKeepingOneShare();
        _submit(vault, _report(2, DAY2, 0, 0, 20_000e6));
        assertEq(vault.trancheNav(2), 6_937_500_000, "its allocation of the 92,500 out");
        uint256 cash = vault.claimableYield(2, carol);
        assertGt(cash, 0);
        assertEq(vault.withdrawable(2), 0);
        vm.prank(carol);
        assertEq(vault.claimYield(2), cash);
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "a real first loss is back");
    }

    function test_heldCashRebuildsEquitysCushionToo() public {
        _wipedEquityKeepingOneShare();
        _submit(vault, _report(2, DAY2, 0, 5_000e6, 0));
        _submit(vault, _report(3, DAY3, 12_000e6, 0, 0));
        assertGt(vault.residualHeld(), 0);
        _realize();
        assertEq(vault.residualHeld(), 0);
        assertEq(vault.claimableYield(2, carol), 0);
        assertGt(vault.trancheNav(2), 1e6);
        assertEq(vault.writtenDown(1), 0);
        assertEq(vault.totalNav(), vault.idleCash() + vault.deployed(), "the rebuilt NAV is cash in the pool");
    }

    function test_withCapitalBackWhatNoClaimIsLeftOnStillReachesTheHolderWhoStayed() public {
        _wipedEquityKeepingOneShare();
        _submit(vault, _report(2, DAY2, 0, 0, 7_500e6));
        uint256 cushion = vault.trancheNav(2);
        ForgeVaultV2.PerformanceReport memory r = _report(3, DAY3, 0, 0, 0);
        r.principal = 92_500e6;
        _submit(vault, r);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(_exit(carol, 2), cushion);
    }

    function test_returningCapitalBeforeADelinquencyReportDoesNotDodgeTheRedrawLock() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 25_000e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 0, 0);
        r.delinquent = 100_000e6;
        _submit(vault, r);
        assertEq(vault.peakDeployed(), 0);
        vm.prank(carol);
        vault.withdraw(2, 17_500e6);
        assertEq(vault.drawable(), 0, "more is past due than is out");
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDrawable.selector, 0));
        vault.drawdown(100_000e6);
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        assertEq(vault.drawable(), 100_000e6);
    }

    // ---------------------------------------------------------------- a loss that leaves equity thin

    function test_aLossJustShortOfWipingEquityDefaultsThePool() public {
        _fundAndDraw();
        vm.prank(originator);
        vault.returnCapital(50_000e6);
        _submit(vault, _report(1, DAY1, 0, 7_499e6, 0));
        _realize();
        assertEq(vault.trancheNav(2), 1e6, "one dollar of equity under 42,501 out");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.withdrawable(1), 0, "mezz waits behind senior");
    }

    /// @dev Fully drawn, a loss of L leaves 7,500 - L of equity against half its allocation of 100,000 - L.
    function test_aPoolDefaultsWhenEquityFallsUnderHalfItsAllocation() public {
        _fundAndDraw();
        uint256 snap = vm.snapshotState();
        _submit(vault, _report(1, DAY1, 0, 3_896_103_897, 0));
        _realize();
        assertEq(vault.trancheNav(2), 3_603_896_103);
        assertEq(vault.trancheNav(2), vault.deployed() * 750 / 20_000, "exactly half its allocation");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        vm.revertToState(snap);

        _submit(vault, _report(1, DAY1, 0, 3_896_103_898, 0));
        _realize();
        assertEq(vault.trancheNav(2) + 1, vault.deployed() * 750 / 20_000, "one unit under half");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
    }

    function test_incomeLiftsADefaultOnceEquityIsBackAtItsAllocation() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 4_000e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.drawable(), 0);
        _submit(vault, _report(2, DAY2, 10_000e6, 0, 0));
        assertEq(vault.writtenDown(2), 0, "equity's share of the income restores its write-down");
        assertEq(vault.trancheNav(2), 7_500e6);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "over its allocation of the 96,000 out");
    }

    // ---------------------------------------------------------------- a default lifts once equity is rebuilt

    /// @dev 60/20/20 at one basis point a year, fully drawn. A 20,000,000-unit loss wipes equity and defaults the
    ///      pool; equity's holder leaves all but one share, which forfeits all but one unit of its write-down.
    function _defaultWithEquitysWriteDownForfeited() internal {
        ForgeFactoryV2.CreatePoolParams memory p =
            _params([uint16(6000), uint16(2000), uint16(2000)], [uint32(1), uint32(1), uint32(1)], 1 hours);
        vault = _poolFromAnotherFactoryWith(p);
        _deposit(alice, 0, 60_000_000);
        _deposit(bob, 1, 20_000_000);
        _deposit(carol, 2, 20_000_000);
        vm.prank(originator);
        vault.drawdown(100_000_000);
        _fund(originator, 100_000_000);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 21, 20_000_000, 0);
        r.periodDays = 1;
        _submit(vault, r);
        _realize();
        vm.prank(carol);
        assertEq(vault.withdraw(2, 20_000_000 - 1), 0);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.writtenDown(2), 1);
        assertEq(vault.deployed(), 80_000_000);
    }

    function test_aReportThatRebuildsEquityLiftsTheDefault() public {
        _defaultWithEquitysWriteDownForfeited();
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, 21, 0, 16_000_000);
        r.periodDays = 1;
        _submit(vault, r);
        assertEq(vault.writtenDown(2), 0);
        assertEq(vault.trancheNav(2), 16_000_000, "its allocation of the 80,000,000 out");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(vault.withdrawable(0), 12_000_000, "senior keeps 48,000,000 behind the capital out");
        assertEq(vault.withdrawable(1), 4_000_000, "mezz takes its share of the cash");
        vm.prank(originator);
        vault.returnCapital(10_000_000);
        assertEq(vault.drawable(), 10_000_000, "covered capital can go back out");
    }

    /// @dev A loss reported in the default holds equity's cash: 16,100,000 once the coupons are paid and the last
    ///      unit of its write-down is restored.
    function _heldCashOverAForfeitedWriteDown() internal {
        _defaultWithEquitysWriteDownForfeited();
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, 16_100_022, 100_000, 0);
        r.periodDays = 1;
        _submit(vault, r);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        assertEq(vault.residualHeld(), 16_100_000);
        assertEq(vault.writtenDown(2), 0);
    }

    function test_heldCashThatRebuildsEquityLiftsTheDefaultWhenTheLossIsVetoed() public {
        _heldCashOverAForfeitedWriteDown();
        uint256 vetoId10 = vault.lossId();
        vm.prank(guardian);
        vault.vetoLoss(vetoId10);
        assertEq(vault.trancheNav(2), 16_000_000, "its allocation of the 80,000,000 out");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        assertEq(vault.withdrawable(1), 4_000_000);
    }

    function test_heldCashThatRebuildsEquityLiftsTheDefaultWhenTheLossIsRealized() public {
        _heldCashOverAForfeitedWriteDown();
        _realize();
        assertEq(vault.writtenDown(1), 0, "held cash restores mezz first");
        assertEq(vault.trancheNav(2), 15_980_000, "then rebuilds equity to its allocation of the 79,900,000 out");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
    }

    // ---------------------------------------------------------------- rounding in the yield index

    /// @dev One unit of interest over 3,000,000 senior shares: the index rounds the only holder's claim to zero.
    function test_yieldTheIndexRoundsAwayGoesToTheTranchesLastHolder() public {
        ForgeFactoryV2.CreatePoolParams memory p =
            _params([uint16(6000), uint16(2000), uint16(2000)], [uint32(2), uint32(1), uint32(1)], 1 hours);
        p.capacity = 5_000_000;
        vault = _poolFromAnotherFactoryWith(p);
        _deposit(alice, 0, 3_000_000);
        _deposit(bob, 1, 1_000_000);
        _deposit(carol, 2, 1_000_000);
        vm.prank(originator);
        vault.drawdown(5_000_000);
        _fund(originator, 5_000_001);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1, 0, 0);
        r.periodDays = 1;
        r.principal = 5_000_000;
        _submit(vault, r);
        assertEq(vault.yieldReserved(), 1);
        assertEq(vault.claimableYield(0, alice), 0, "her share of the index rounds to zero");

        assertEq(_exit(alice, 0), 3_000_000);
        assertEq(vault.claimableYield(0, alice), 1, "the last senior share out takes the unit");
        vm.prank(alice);
        assertEq(vault.claimYield(0), 1);
        assertEq(_exit(bob, 1), 1_000_000);
        assertEq(_exit(carol, 2), 1_000_000);
        vm.prank(originator);
        vault.close();
        assertEq(vault.yieldReserved(), 0, "nothing stays reserved in a closed pool");
        assertEq(usd.balanceOf(address(vault)), 0);
    }

    /// @dev Two senior holders of any split and two reports of any interest; then everyone leaves and claims.
    function testFuzz_everyUnitOfYieldReachesAHolder(uint256 aliceIn, uint256 interest1, uint256 interest2) public {
        aliceIn = bound(aliceIn, 1, 75_000e6 - 1);
        interest1 = bound(interest1, 1, 20_000e6);
        interest2 = bound(interest2, 1, 20_000e6);
        _deposit(alice, 0, aliceIn);
        _deposit(dave, 0, 75_000e6 - aliceIn);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        _submit(vault, _report(1, DAY1, interest1, 0, 0));
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY2, interest2, 0, 0);
        r.principal = 100_000e6;
        _submit(vault, r);

        uint256 reserved = vault.yieldReserved();
        uint256 paid;
        address[4] memory who = [alice, dave, bob, carol];
        uint8[4] memory tranche = [uint8(0), 0, 1, 2];
        for (uint256 i = 0; i < 4; ++i) {
            vm.startPrank(who[i]);
            vault.withdraw(tranche[i], vault.sharesOf(tranche[i], who[i]));
            paid += vault.claimYield(tranche[i]);
            vm.stopPrank();
        }
        assertEq(paid, reserved, "every reserved unit reached a holder");
        assertEq(vault.yieldReserved(), 0);
        vm.prank(originator);
        vault.close();
        assertEq(usd.balanceOf(address(vault)), 0, "nothing stays in a closed pool");
    }

    // ---------------------------------------------------------------- the factory's timelock bounds

    function test_aFactoryCannotRequireALongerTimelockThanAnyPoolCanHave() public {
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.BadTimelock.selector, uint64(30 days + 1)));
        new ForgeFactoryV2(address(usd), guardian, treasury, 0, 30 days + 1);
    }

    function test_aFactoryAtTheLongestMinimumStillCreatesPools() public {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 30 days);
        f.setSealApproved(address(seal), true);
        ForgeVaultV2 v = ForgeVaultV2(f.createPool(_params(alloc, apr, 30 days), _proofs(DAY0)));
        vm.stopPrank();
        assertEq(v.lossTimelock(), 30 days);
    }
    function test_aPoolsCapacityStaysWithinItsArithmetic() public {
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.capacity = uint256(type(uint128).max) + 1;
        vm.expectRevert(ForgeFactoryV2.BadCapacity.selector);
        _create(p, _proofs(DAY0));
        p.capacity = type(uint128).max;
        vault = _poolFromAnotherFactoryWith(p);
        assertEq(_deposit(alice, 0, 75_000e6), 75_000e6);
    }

    // ---------------------------------------------------------------- the first period starts when capital goes out

    /// @dev Created on the August 1 seal, the pool sits Open until October 30, when 100,000 goes out.
    function _drawOnOctober30() internal {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.warp(Days.start(DAY3) + 12 hours);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
    }

    function test_daysAPoolSatOpenEarnNoCoupon() public {
        _drawOnOctober30();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY3, 10_000e6, 0, 0);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY3);
        r.periodDays = 90; // August 1 to October 30
        bytes memory sig = _sign(vault, r, publisherPk);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, uint16(90)));
        vm.prank(originator);
        vault.submitReport(r, proofs, sig);
        r.periodDays = 2;
        sig = _sign(vault, r, publisherPk);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, uint16(2)));
        vm.prank(originator);
        vault.submitReport(r, proofs, sig);

        r.periodDays = 1; // October 30, the day capital went out
        _submit(vault, r);
        assertEq(vault.claimableYield(0, alice), 12_150_000, "one day of senior's coupon, not 1,109.25");
        assertEq(vault.claimableYield(1, bob), 5_197_500, "one day of mezz's coupon, not 474.51");
    }

    function test_aReportOnADayBeforeCapitalWentOutIsRefused() public {
        _drawOnOctober30();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY2, 0, 0, 0);
        r.periodDays = 1;
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY2);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, uint16(1)));
        vm.prank(originator);
        vault.submitReport(r, proofs, sig);
    }

    /// @dev A pool created the day before its seal day lends at once; its first period still starts at the seal.
    function test_theFirstPeriodNeverStartsBeforeTheSealDay() public {
        vm.warp(Days.start(DAY1) - 12 hours);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.sealDay = DAY1;
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 60);
        f.setSealApproved(address(seal), true);
        vault = ForgeVaultV2(f.createPool(p, _proofs(DAY1)));
        vm.stopPrank();
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY2, 0, 0, 0);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY2);
        r.periodDays = 31;
        bytes memory sig = _sign(vault, r, publisherPk);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, uint16(31)));
        vm.prank(originator);
        vault.submitReport(r, proofs, sig);
        r.periodDays = 30; // August 31 to September 30
        _submit(vault, r);
        assertEq(vault.lastPeriod(), 1);
    }

    // ---------------------------------------------------------------- a cure in the report a loss falls due in

    function test_aPoolCuredInTheReportALossFallsDueInStaysActiveAfterASmallLoss() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 527_492_500, 4_000e6, 0)); // the period's coupons, and a 4,000 loss
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        // The coupons (527.4925), then 4,000 of equity's share restores its write-down and 100 is held, as 500 falls due.
        _submit(vault, _report(2, DAY2, 527_492_500 + 4_100e6, 500e6, 0));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        assertEq(vault.writtenDown(2), 0, "every write-down is cleared");
        assertEq(vault.trancheNav(2), 7_500e6, "equity is over its allocation of the 96,000 out");
        assertEq(vault.residualHeld(), 100e6);
        _realize();
        assertEq(vault.trancheNav(2), 7_100e6, "the 500 loss, less the 100 held");
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "a loss leaving equity over half stays Active");
    }

    // ---------------------------------------------------------------- withdrawals in a default

    function test_inADefaultAJuniorTakesTheIdleCashAboveTheNavOverIt() public {
        _deposit(alice, 0, 100_000e6);
        _deposit(bob, 1, 100_000e6);
        _deposit(carol, 2, 50_000e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        _submit(vault, _report(1, DAY1, 0, 100_000e6, 0));
        _realize();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
        assertEq(vault.trancheNav(0), 100_000e6);
        assertEq(vault.idleCash(), 150_000e6);
        assertEq(vault.withdrawable(1), 50_000e6, "mezz takes the idle cash above senior's NAV");
        assertEq(vault.withdrawable(2), 0);
    }
}
