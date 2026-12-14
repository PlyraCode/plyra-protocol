// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeV2Base, MerkleTestLib} from "./ForgeV2Base.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2, ForgeVaultV2Deployer} from "../../../src/forge/ForgeFactoryV2.sol";
import {MockPortfolioSeal} from "../../../src/mocks/MockPortfolioSeal.sol";
import {WaterfallDistributor} from "../../../src/libraries/WaterfallDistributor.sol";

contract ForgeVaultV2Test is ForgeV2Base {
    // ===================== Tape binding =====================

    function test_construction_bindsSealedTape() public view {
        assertEq(vault.tapeRoot(), _poolRoot(DAY0), "tape root is the SimpleMerkleTree root of the pool leaves");
        assertEq(vault.loanCount(), POOL_LOANS);
        assertEq(vault.tenant(), TENANT);
        assertEq(vault.sealDay(), DAY0);
        assertEq(vault.lastReportDay(), DAY0);
        assertEq(address(vault.portfolioSeal()), address(seal));
        assertEq(address(vault.asset()), address(usd));
        assertEq(vault.originator(), originator);
        assertEq(vault.guardian(), guardian);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Open));
        assertEq(vault.capacity(), CAPACITY);
        assertEq(vault.allocationBps(0), 7500);
        assertEq(vault.aprBps(2), 2000);
    }

    function test_tapeRoot_isProvableForEachLoan() public view {
        bytes32[] memory leaves = books[DAY0].poolLeaves;
        bytes32[] memory t = MerkleTestLib.tree(leaves);
        for (uint256 i = 0; i < leaves.length; ++i) {
            bytes32[] memory p = MerkleTestLib.proof(t, i);
            bytes32 node = leaves[i];
            for (uint256 k = 0; k < p.length; ++k) {
                node = node < p[k] ? keccak256(abi.encode(node, p[k])) : keccak256(abi.encode(p[k], node));
            }
            assertEq(node, vault.tapeRoot());
        }
    }

    function test_construction_revertsWhenLoanNotInSealedBook() public {
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY0);
        proofs[2].recordHash = keccak256("altered record");
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoanNotSealed.selector, 2));
        _create(_params(alloc, apr, 1 hours), proofs);
    }

    function test_construction_revertsWhenProvenAgainstWrongDay() public {
        vm.warp(NOW);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.sealDay = DAY1; // proofs are for DAY0
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoanNotSealed.selector, 0));
        _create(p, _proofs(DAY0));
    }

    function test_construction_revertsOnDuplicateOrUnsortedLoans() public {
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY0);
        ForgeVaultV2.LoanProof[] memory dup = new ForgeVaultV2.LoanProof[](proofs.length);
        for (uint256 i = 0; i < proofs.length; ++i) {
            dup[i] = proofs[i];
        }
        dup[1] = proofs[0];
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoansNotAscending.selector, 1));
        _create(_params(alloc, apr, 1 hours), dup);

        ForgeVaultV2.LoanProof memory tmp = proofs[0];
        proofs[0] = proofs[1];
        proofs[1] = tmp;
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoansNotAscending.selector, 1));
        _create(_params(alloc, apr, 1 hours), proofs);
    }

    function test_construction_revertsOnEmptyTape() public {
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadLoanCount.selector, 0));
        _create(_params(alloc, apr, 1 hours), new ForgeVaultV2.LoanProof[](0));
    }

    function test_construction_revertsOutsideBands() public {
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY0);
        // equity 25% is above the 20% band
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AllocationOutOfBand.selector, 2, 2500, 500, 2000));
        _create(_params([uint16(6000), uint16(1500), uint16(2500)], apr, 1 hours), proofs);
        // senior 90% is above the 85% band
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AllocationOutOfBand.selector, 0, 9000, 5000, 8500));
        _create(_params([uint16(9000), uint16(500), uint16(500)], apr, 1 hours), proofs);
        // mezz 5% is below the 10% band
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AllocationOutOfBand.selector, 1, 500, 1000, 3500));
        _create(_params([uint16(8000), uint16(500), uint16(1500)], apr, 1 hours), proofs);
        // in band but not 100%
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AllocationSum.selector, 9900));
        _create(_params([uint16(7500), uint16(1650), uint16(750)], apr, 1 hours), proofs);
        // zero coupon and coupon over the cap
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AprOutOfBand.selector, 0, 0));
        _create(_params(alloc, [uint32(0), uint32(1100), uint32(2000)], 1 hours), proofs);
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.AprOutOfBand.selector, 2, 100_001));
        _create(_params(alloc, [uint32(600), uint32(1100), uint32(100_001)], 1 hours), proofs);
    }

    function test_construction_revertsOnBadTimelockAndCapacity() public {
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY0);
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.TimelockTooShort.selector, 60));
        _create(_params(alloc, apr, 59), proofs);
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.BadTimelock.selector, uint64(31 days)));
        _create(_params(alloc, apr, 31 days), proofs);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.capacity = 0;
        vm.expectRevert(ForgeFactoryV2.BadCapacity.selector);
        _create(p, proofs);
    }

    // ===================== Factory =====================

    function test_factory_registersPool() public {
        vm.warp(NOW);
        assertEq(factory.poolCount(), 1);
        assertEq(factory.pools(0), address(vault));
        assertTrue(factory.isPool(address(vault)));
        vm.expectEmit(true, false, true, false);
        emit ForgeFactoryV2.PoolCreated(1, address(0), originator, address(seal), TENANT, DAY1, bytes32(0), 3, "Demo pool");
        address second = _create(_paramsOn(DAY1), _threeLoansOutsideThePool());
        assertEq(factory.pools(1), second);
    }

    function _paramsOn(uint32 day) internal view returns (ForgeFactoryV2.CreatePoolParams memory p) {
        p = _params(alloc, apr, 1 hours);
        p.sealDay = day;
    }

    /// @dev Three loans of DAY1's book that are not in the pool, leaves ascending.
    function _threeLoansOutsideThePool() internal view returns (ForgeVaultV2.LoanProof[] memory proofs) {
        uint256[3] memory ids = [uint256(106), 107, 108];
        bytes32[] memory leaves = new bytes32[](3);
        for (uint256 i = 0; i < 3; ++i) {
            leaves[i] = _leaf(_salt(ids[i], DAY1), _recordHash(ids[i], DAY1), DAY1);
        }
        bytes32[] memory sorted = MerkleTestLib.sortAsc(leaves);
        proofs = new ForgeVaultV2.LoanProof[](3);
        for (uint256 k = 0; k < 3; ++k) {
            for (uint256 i = 0; i < 3; ++i) {
                if (leaves[i] != sorted[k]) continue;
                proofs[k].salt = _salt(ids[i], DAY1);
                proofs[k].recordHash = _recordHash(ids[i], DAY1);
                proofs[k].proof = MerkleTestLib.proof(books[DAY1].tree, _indexOf(books[DAY1].sortedLeaves, sorted[k]));
            }
        }
    }

    function test_factory_refusesUnapprovedSeal() public {
        MockPortfolioSeal other = new MockPortfolioSeal(owner);
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.seal = address(other);
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.SealNotApproved.selector, address(other)));
        _create(p, _proofs(DAY0));
    }

    function test_factory_refusesTenantWithoutPublisher() public {
        ForgeFactoryV2.CreatePoolParams memory p = _params(alloc, apr, 1 hours);
        p.tenant = keccak256("unknown");
        vm.expectRevert(abi.encodeWithSelector(ForgeFactoryV2.NoPublisher.selector, p.tenant));
        _create(p, _proofs(DAY0));
    }

    function test_factory_onlyOwnerApprovesSeals_andTwoStepOwnership() public {
        vm.expectRevert(ForgeFactoryV2.NotOwner.selector);
        factory.setSealApproved(address(1), true);
        address next = makeAddr("next");
        vm.prank(owner);
        factory.transferOwnership(next);
        vm.expectRevert(ForgeFactoryV2.NotOwner.selector);
        factory.acceptOwnership();
        vm.prank(next);
        factory.acceptOwnership();
        assertEq(factory.owner(), next);
    }

    function test_deployer_onlyFactory() public {
        ForgeVaultV2Deployer d = factory.deployer();
        vm.expectRevert(ForgeVaultV2Deployer.NotFactory.selector);
        d.deploy("");
    }

    // ===================== Deposits and drawdown =====================

    function test_deposit_mintsSharesAtNav_andCapsAtAllocation() public {
        uint256 s = _deposit(alice, 0, 10_000e6);
        assertEq(s, 10_000e6);
        assertEq(vault.sharesOf(0, alice), 10_000e6);
        assertEq(vault.trancheNav(0), 10_000e6);
        assertEq(vault.idleCash(), 10_000e6);
        // equity cap = 7.5% of 1,000,000 = 75,000
        _fund(carol, 80_000e6);
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverCapacity.selector, 2, 75_000e6));
        vault.deposit(2, 75_000e6 + 1);
    }

    function test_deposit_rejectsZeroAndBadTranche() public {
        vm.expectRevert(ForgeVaultV2.ZeroAmount.selector);
        vault.deposit(0, 0);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadTranche.selector, 3));
        vault.deposit(3, 1);
    }

    function test_drawdown_keepsSubordination() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 5_000e6); // equity covers only 5,000 / 7.5% = 66,666.66
        uint256 limit = vault.drawable();
        assertEq(limit, uint256(5_000e6) * 10_000 / 750);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDrawable.selector, limit));
        vault.drawdown(limit + 1);
        vm.prank(originator);
        vault.drawdown(limit);
        assertEq(vault.deployed(), limit);
        assertEq(usd.balanceOf(originator), limit);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
    }

    function test_drawdown_onlyOriginator_andDepositsCloseOnceFunded() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.expectRevert(ForgeVaultV2.NotOriginator.selector);
        vault.drawdown(1);
        vm.prank(originator);
        vault.drawdown(50_000e6);
        _fund(dave, 1_000e6);
        vm.prank(dave);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Active));
        vault.deposit(0, 1_000e6);
    }

    // ===================== Reports and yield =====================

    function test_report_paysWaterfall_fromReportedCollectionsOnly() public {
        _fundAndDraw();
        // a donation is never yield
        deal(address(usd), address(vault), usd.balanceOf(address(vault)) + 50_000e6);

        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        uint256 payerBefore = usd.balanceOf(originator);
        _submit(vault, r);

        uint256 periodBps = uint256(30) * 10_000 / 365;
        uint256 seniorOwed = uint256(75_000e6) * 600 * periodBps / 1e8;
        uint256 mezzOwed = uint256(17_500e6) * 1100 * periodBps / 1e8;
        uint256 equityRest = 2_000e6 - seniorOwed - mezzOwed;

        assertEq(payerBefore - usd.balanceOf(originator), 2_000e6, "payer remits the reported interest");
        assertApproxEqAbs(vault.claimableYield(0, alice), seniorOwed, 1);
        assertApproxEqAbs(vault.claimableYield(1, bob), mezzOwed, 1);
        assertApproxEqAbs(vault.claimableYield(2, carol), equityRest, 1);
        assertEq(vault.totalDistributed(), 2_000e6);
        assertEq(vault.lastPeriod(), 1);
        assertEq(vault.lastReportDay(), DAY1);

        vm.prank(carol);
        uint256 got = vault.claimYield(2);
        assertApproxEqAbs(got, equityRest, 1);
        assertApproxEqAbs(usd.balanceOf(carol), equityRest, 1);

        // a report with no collections credits nothing even though the vault holds a 50,000 donation
        _submit(vault, _report(2, DAY2, 0, 0, 0));
        assertEq(vault.totalDistributed(), 2_000e6);
    }

    function test_report_seniorFirstWhenCollectionsShort() public {
        _fundAndDraw();
        // 100 is less than the senior coupon
        _submit(vault, _report(1, DAY1, 100e6, 0, 0));
        assertApproxEqAbs(vault.claimableYield(0, alice), 100e6, 1);
        assertEq(vault.claimableYield(1, bob), 0);
        assertEq(vault.claimableYield(2, carol), 0);
    }

    function test_report_protocolFeeGoesToTreasury() public {
        vm.prank(owner);
        ForgeFactoryV2 f2 = new ForgeFactoryV2(address(usd), guardian, treasury, 500, 60);
        vm.prank(owner);
        f2.setSealApproved(address(seal), true);
        vm.prank(owner);
        vault = ForgeVaultV2(f2.createPool(_params(alloc, apr, 1 hours), _proofs(DAY0)));
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 2_000e6, 0, 0));
        assertEq(usd.balanceOf(treasury), 0, "a report does not push to the treasury");
        vault.collectFees();
        assertEq(usd.balanceOf(treasury), 100e6, "5% of 2,000");
        assertEq(vault.feesAccrued(), 0);
        assertEq(vault.totalDistributed(), 1_900e6);
    }

    function test_report_rejectsWrongSigner() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        uint256 impostorPk = 0xBAD;
        bytes memory sig = _sign(vault, r, impostorPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadSigner.selector, vm.addr(impostorPk)));
        vault.submitReport(r, proofs, sig);
    }

    function test_report_rejectsFiguresChangedAfterSigning() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        r.interest = 200_000e6;
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        vm.expectPartialRevert(ForgeVaultV2.BadSigner.selector);
        vault.submitReport(r, proofs, sig);
    }

    function test_report_signatureIsBoundToTheVault() public {
        _fundAndDraw();
        ForgeVaultV2 other = _poolFromAnotherFactory();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        bytes memory sigForOther = _sign(other, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        vm.expectPartialRevert(ForgeVaultV2.BadSigner.selector);
        vault.submitReport(r, proofs, sigForOther);
    }

    function test_report_followsPublisherRotation() public {
        _fundAndDraw();
        uint256 newPk = 0xC0FFEE;
        vm.prank(owner);
        seal.setTenant(TENANT, vm.addr(newPk), address(0));
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        bytes memory oldSig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadSigner.selector, publisher));
        vault.submitReport(r, proofs, oldSig);
        bytes memory newSig = _sign(vault, r, newPk);
        vm.prank(originator);
        vault.submitReport(r, proofs, newSig);
        assertEq(vault.lastPeriod(), 1);
    }

    function test_report_rejectsPeriodGapReplayAndStaleDay() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(2, DAY1, 1e6, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.startPrank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriod.selector, 1));
        vault.submitReport(r, proofs, sig);
        vm.stopPrank();

        ForgeVaultV2.PerformanceReport memory r1 = _report(1, DAY1, 1e6, 0, 0);
        _submit(vault, r1);
        // replaying the accepted report is refused
        bytes memory sig1 = _sign(vault, r1, publisherPk);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriod.selector, 2));
        vault.submitReport(r1, proofs, sig1);
        // period 2 must be after DAY1
        ForgeVaultV2.PerformanceReport memory r2 = _report(2, DAY1, 1e6, 0, 0);
        bytes memory sig2 = _sign(vault, r2, publisherPk);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadDay.selector, DAY1));
        vault.submitReport(r2, proofs, sig2);
    }

    function test_report_rejectsLoansNotInThatDaysSeal() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        r.loansRoot = _poolRoot(DAY0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory stale = _proofs(DAY0); // DAY0 records are not in DAY1's book
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoanNotSealed.selector, 0));
        vault.submitReport(r, stale, sig);
    }

    function test_report_rejectsLoansRootThatDoesNotMatchProvenLoans() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        r.loansRoot = keccak256("some other set of loans");
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoansRootMismatch.selector, _poolRoot(DAY1)));
        vault.submitReport(r, proofs, sig);
    }

    function test_report_rejectsWrongLoanCount() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        ForgeVaultV2.LoanProof[] memory all = _proofs(DAY1);
        ForgeVaultV2.LoanProof[] memory fewer = new ForgeVaultV2.LoanProof[](all.length - 1);
        for (uint256 i = 0; i < fewer.length; ++i) {
            fewer[i] = all[i];
        }
        bytes memory sig = _sign(vault, r, publisherPk);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoanCountMismatch.selector, uint32(POOL_LOANS)));
        vault.submitReport(r, fewer, sig);
        r.loanCount = uint32(POOL_LOANS - 1);
        sig = _sign(vault, r, publisherPk);
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LoanCountMismatch.selector, uint32(POOL_LOANS)));
        vault.submitReport(r, fewer, sig);
    }

    function test_report_rejectedBeforeFunding() public {
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Open));
        vault.submitReport(r, proofs, sig);
    }

    function test_report_rejectsBadPeriodDays() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        r.periodDays = 0;
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.BadPeriodDays.selector, 0));
        vault.submitReport(r, proofs, sig);
    }

    function test_report_anyoneMaySubmit_payerIsTheSubmitter() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 2_000e6, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        address relayer = makeAddr("relayer");
        deal(address(usd), relayer, 2_000e6);
        vm.prank(relayer);
        usd.approve(address(vault), 2_000e6);
        vm.prank(relayer);
        vault.submitReport(r, proofs, sig);
        assertEq(usd.balanceOf(relayer), 0);
    }

    // ===================== Losses =====================

    function test_loss_waitsTimelock_thenEquityFirst() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 3_000e6, 0));
        (uint32 period, uint256 amount, uint64 executeAfter) = vault.pendingLoss();
        assertEq(period, 1);
        assertEq(amount, 3_000e6);
        assertEq(executeAfter, block.timestamp + 1 hours);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));

        // withdrawals are frozen
        assertEq(vault.withdrawable(0), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Impaired));
        vault.withdraw(0, 1e6);

        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.LossTimelocked.selector, executeAfter));
        vault.realizeLoss();

        vm.warp(executeAfter);
        vault.realizeLoss();
        assertEq(vault.trancheNav(2), 4_500e6, "equity absorbs the whole 3,000");
        assertEq(vault.trancheNav(1), 17_500e6);
        assertEq(vault.trancheNav(0), 75_000e6);
        assertEq(vault.deployed(), 97_000e6);
        assertEq(vault.totalLossRealized(), 3_000e6);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active), "equity not exhausted");
    }

    function test_loss_throughEquityIntoMezz_defaults() public {
        _fundAndDraw();
        // defaulted 11,000, recovered 1,000 -> net 10,000
        _submit(vault, _report(1, DAY1, 0, 11_000e6, 1_000e6));
        assertEq(vault.deployed(), 99_000e6, "the recovery came back as cash");
        vm.warp(block.timestamp + 1 hours);
        vm.expectEmit(true, false, false, true);
        emit ForgeVaultV2.LossRealized(1, 10_000e6, [uint256(0), 2_500e6, 7_500e6]);
        vault.realizeLoss();
        assertEq(vault.trancheNav(2), 0);
        assertEq(vault.trancheNav(1), 15_000e6);
        assertEq(vault.trancheNav(0), 75_000e6);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));
    }

    function test_loss_aboveDeployedCapitalIsRefused() public {
        _fundAndDraw();
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 0, 100_000e6 + 1, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDeployed.selector, 100_000e6));
        vault.submitReport(r, proofs, sig);
    }

    function test_loss_wholeBook() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 100_000e6, 0));
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(vault.totalLossRealized(), 100_000e6);
        assertEq(vault.deployed(), 0);
        assertEq(vault.totalNav(), 0);
    }

    function test_loss_secondWhilePendingGathersBehindIt() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 3_000e6, 0));
        _submit(vault, _report(2, DAY2, 0, 1_000e6, 0));
        (uint32 period, uint256 amount,) = vault.pendingLoss();
        assertEq(period, 1);
        assertEq(amount, 3_000e6, "the pending loss does not grow past its own timelock");
        assertEq(vault.gatheredLoss(), 4_000e6);
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(vault.gatheredLoss(), 1_000e6);
        _submit(vault, _report(3, DAY3, 0, 0, 0));
        (, amount,) = vault.pendingLoss();
        assertEq(amount, 1_000e6, "the next report queues what gathered");
    }

    function test_loss_recoveryAboveDefaultsIsIncome() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 0, 500e6));
        assertEq(vault.totalDistributed(), 500e6);
        (, uint256 amount,) = vault.pendingLoss();
        assertEq(amount, 0);
    }

    function test_report_writtenOffEquityGetsNoResidual() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 11_000e6, 1_000e6)); // equity wiped
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        uint256 before = usd.balanceOf(originator);
        _submit(vault, _report(2, DAY2, 2_000e6, 0, 0));
        uint256 periodBps = uint256(30) * 10_000 / 365;
        uint256 seniorFirst = uint256(75_000e6) * 600 * periodBps / 1e8; // period 1 went unpaid and carried forward
        uint256 mezzFirst = uint256(17_500e6) * 1100 * periodBps / 1e8;
        // Period 2 accrues on the 99,000 out after the 1,000 recovery, by allocation: the capital written off
        // during it stays with the tranches that lent it (PLYRA1-11).
        uint256 seniorOwed = uint256(74_250e6) * 600 * periodBps / 1e8;
        uint256 mezzOwed = uint256(17_325e6) * 1100 * periodBps / 1e8;
        assertEq(vault.claimableYield(2, carol), 0, "equity is paid only after the write-downs are restored");
        assertEq(
            vault.trancheNav(1),
            15_000e6 + (2_000e6 - seniorFirst - seniorOwed - mezzFirst - mezzOwed),
            "what is left restores mezz"
        );
        assertEq(before - usd.balanceOf(originator), 2_000e6, "the whole report reaches the pool");
    }

    function test_veto_guardianOnly_restoresStatus() public {
        _fundAndDraw();
        _submit(vault, _report(1, DAY1, 0, 3_000e6, 0));
        uint256 vetoId4 = vault.lossId();
        vm.expectRevert(ForgeVaultV2.NotGuardian.selector);
        vault.vetoLoss(vetoId4);
        uint256 vetoId5 = vault.lossId();
        vm.prank(guardian);
        vault.vetoLoss(vetoId5);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Active));
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(ForgeVaultV2.NoPendingLoss.selector);
        vault.realizeLoss();
        assertEq(vault.totalNav(), 100_000e6, "nothing written down");
    }

    // ===================== Withdrawals =====================

    function test_withdraw_beforeFundingIsFull() public {
        _deposit(alice, 0, 10_000e6);
        vm.prank(alice);
        uint256 got = vault.withdraw(0, 10_000e6);
        assertEq(got, 10_000e6);
        assertEq(usd.balanceOf(alice), 10_000e6);
        assertEq(vault.totalNav(), 0);
    }

    function test_withdraw_whileDeployed_keepsTrancheShareOfDeployed() public {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(80_000e6); // idle 20,000
        // senior locked = 75% of 80,000 = 60,000 -> 15,000 withdrawable
        assertEq(vault.withdrawable(0), 15_000e6);
        // equity locked = 6,000 -> 1,500 withdrawable
        assertEq(vault.withdrawable(2), 1_500e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverWithdrawable.selector, 15_000e6));
        vault.withdraw(0, 15_000e6 + 1);
        vm.prank(alice);
        vault.withdraw(0, 15_000e6);
        assertEq(vault.maxWithdrawShares(0, alice), 0);
    }

    function test_withdraw_afterWriteDown_isProRataNav() public {
        _deposit(alice, 0, 60_000e6);
        _deposit(dave, 0, 15_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        _submit(vault, _report(1, DAY1, 0, 10_000e6, 0)); // 10,000 vault-scale loss
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));

        // the originator returns what is left of the capital
        vm.prank(originator);
        vault.returnCapital(90_000e6);
        assertEq(vault.deployed(), 0);
        assertEq(vault.idleCash(), 90_000e6);

        // withdrawals stay open after the write-down
        vm.prank(alice);
        assertEq(vault.withdraw(0, 60_000e6), 60_000e6);
        vm.prank(dave);
        assertEq(vault.withdraw(0, 15_000e6), 15_000e6);
        vm.prank(bob);
        assertEq(vault.withdraw(1, 17_500e6), 15_000e6, "mezz takes 2,500 of the loss pro-rata");
        assertEq(vault.previewWithdraw(2, 7_500e6), 0, "equity wiped");
        vm.prank(carol);
        assertEq(vault.withdraw(2, 7_500e6), 0, "a wiped-out holder can still leave");
        assertEq(vault.totalShares(2), 0);
        assertEq(vault.totalNav(), 0);
    }

    function test_withdraw_twoHoldersSplitNavProRata() public {
        _deposit(bob, 1, 10_500e6);
        _deposit(dave, 1, 7_000e6);
        _deposit(alice, 0, 75_000e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
        _submit(vault, _report(1, DAY1, 0, 11_000e6, 0)); // 11,000 vault-scale: mezz loses 3,500
        vm.warp(block.timestamp + 1 hours);
        vault.realizeLoss();
        vm.prank(originator);
        vault.returnCapital(89_000e6);
        vm.prank(alice);
        vault.withdraw(0, 75_000e6);
        vm.prank(bob);
        uint256 b = vault.withdraw(1, 10_500e6);
        vm.prank(dave);
        uint256 d = vault.withdraw(1, 7_000e6);
        assertEq(b, 8_400e6, "60% of 14,000");
        assertEq(d, 5_600e6, "40% of 14,000");
    }

    function test_withdraw_insufficientShares() public {
        _deposit(alice, 0, 1_000e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.InsufficientShares.selector, 1_000e6));
        vault.withdraw(0, 1_001e6);
    }

    // ===================== Close =====================

    function test_close_requiresCapitalBack_thenMatured() public {
        _fundAndDraw();
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.CapitalOutstanding.selector, 100_000e6));
        vault.close();
        vm.prank(originator);
        vault.returnCapital(100_000e6);
        _submit(vault, _report(1, DAY1, 1_000e6, 0, 0)); // the period the capital was out
        vm.prank(originator);
        vault.close();
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Matured));
        assertEq(vault.drawable(), 0);
        ForgeVaultV2.PerformanceReport memory r = _report(1, DAY1, 1e6, 0, 0);
        bytes memory sig = _sign(vault, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(DAY1);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.WrongStatus.selector, ForgeVaultV2.Status.Matured));
        vault.submitReport(r, proofs, sig);
        vm.prank(alice);
        assertEq(vault.withdraw(0, 75_000e6), 75_000e6);
    }

    function test_returnCapital_cannotExceedDeployed() public {
        _fundAndDraw();
        vm.prank(originator);
        vm.expectRevert(abi.encodeWithSelector(ForgeVaultV2.OverDeployed.selector, 100_000e6));
        vault.returnCapital(100_000e6 + 1);
    }

    // ===================== Full lifecycle =====================

    function test_fullLifecycle() public {
        // 1. Sealed tape bound at creation (setUp). Investors fund the structure.
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        assertEq(vault.totalNav(), 100_000e6);

        // 2. Originator draws the capital to fund the sealed loans.
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);

        // 3. Period 1: signed report, proven against DAY1's seal, collections through the waterfall.
        _submit(vault, _report(1, DAY1, 2_000e6, 0, 0));
        uint256 aliceYield = vault.claimableYield(0, alice);
        uint256 bobYield = vault.claimableYield(1, bob);
        uint256 carolYield = vault.claimableYield(2, carol);
        assertApproxEqAbs(aliceYield + bobYield + carolYield, 2_000e6, 3);
        assertGt(carolYield, bobYield);

        // 4. Period 2: defaults, a loss queued behind the timelock.
        _submit(vault, _report(2, DAY2, 500e6, 11_000e6, 1_000e6));
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Impaired));
        vm.warp(block.timestamp + 1 hours);

        // 5. Loss realized junior-first: equity 7,500 wiped, mezzanine takes 2,500.
        vault.realizeLoss();
        assertEq(vault.trancheNav(2), 0);
        assertEq(vault.trancheNav(1), 15_000e6);
        assertEq(vault.trancheNav(0), 75_000e6);
        assertEq(uint8(vault.status()), uint8(ForgeVaultV2.Status.Defaulted));

        // 6. Period 3: collections continue on the remaining capital.
        _submit(vault, _report(3, DAY3, 900e6, 0, 0));

        // 7. Capital back, pro-rata withdrawals and yield claims. Write-downs remain, so the pool stays open.
        vm.prank(originator);
        vault.returnCapital(89_000e6);
        vm.prank(originator);
        vm.expectRevert(ForgeVaultV2.WriteDownsOutstanding.selector);
        vault.close();

        vm.prank(alice);
        assertEq(vault.withdraw(0, 75_000e6), 75_000e6);
        vm.prank(bob);
        assertEq(vault.withdraw(1, 17_500e6), 15_000e6 + vault.totalRestored(), "and what interest restored");
        vm.prank(alice);
        vault.claimYield(0);
        vm.prank(bob);
        vault.claimYield(1);
        vm.prank(carol);
        vault.claimYield(2);
        assertEq(vault.totalNav(), 0);
        assertEq(vault.idleCash(), 0);
        assertLe(vault.yieldReserved(), 3, "only rounding dust remains reserved");
        assertGe(usd.balanceOf(address(vault)), vault.yieldReserved());
    }

    // ===================== Fuzz =====================

    function testFuzz_waterfall_conservesAndPrioritizes(
        uint128 totalYield,
        uint96 navS,
        uint96 navM,
        uint96 navE,
        uint16 aprS,
        uint16 aprM,
        uint16 days_
    ) public pure {
        uint256 periodDays = bound(days_, 1, 366);
        WaterfallDistributor.TrancheState[3] memory st;
        st[0] = WaterfallDistributor.TrancheState(bound(aprS, 1, 100_000), uint256(navS) + 1, uint256(navS) + 1);
        st[1] = WaterfallDistributor.TrancheState(bound(aprM, 1, 100_000), uint256(navM) + 1, uint256(navM) + 1);
        st[2] = WaterfallDistributor.TrancheState(2000, uint256(navE) + 1, uint256(navE) + 1);
        uint256 pBps = periodDays * 10_000 / 365;
        WaterfallDistributor.DistributionResult memory r =
            WaterfallDistributor.distributeYield(totalYield, st, pBps, [uint256(0), 0, 0]);
        assertEq(r.amounts[0] + r.amounts[1] + r.amounts[2], totalYield, "every collected dollar is assigned");
        uint256 seniorOwed = st[0].depositValue * st[0].targetApr * pBps / 1e8;
        uint256 mezzOwed = st[1].depositValue * st[1].targetApr * pBps / 1e8;
        assertLe(r.amounts[0], seniorOwed);
        assertLe(r.amounts[1], mezzOwed);
        if (r.amounts[1] > 0) assertEq(r.amounts[0], seniorOwed, "mezz paid only after senior is whole");
        if (r.amounts[2] > 0) assertEq(r.amounts[1], mezzOwed, "equity paid only after mezz is whole");
    }

    function testFuzz_allocateLoss_juniorFirst(uint128 loss, uint96 navS, uint96 navM, uint96 navE) public pure {
        uint256[3] memory navs = [uint256(navS), uint256(navM), uint256(navE)];
        WaterfallDistributor.LossResult memory r = WaterfallDistributor.allocateLoss(loss, navs);
        uint256 sum = navs[0] + navs[1] + navs[2];
        assertEq(r.totalAbsorbed, loss < sum ? loss : sum);
        assertEq(r.losses[0] + r.losses[1] + r.losses[2], r.totalAbsorbed);
        for (uint256 i = 0; i < 3; ++i) {
            assertLe(r.losses[i], navs[i]);
        }
        if (r.losses[1] > 0) assertEq(r.losses[2], navs[2], "mezz loses only after equity is gone");
        if (r.losses[0] > 0) assertEq(r.losses[1], navs[1], "senior loses only after mezz is gone");
    }

    function testFuzz_vault_lossAndWithdrawalsConserveValue(
        uint64 depS,
        uint64 depM,
        uint64 depE,
        uint64 lossSeed,
        uint64 interestSeed
    ) public {
        uint256 s = bound(depS, 1e6, 750_000e6);
        uint256 m = bound(depM, 1e6, 175_000e6);
        uint256 e = bound(depE, 1e6, 75_000e6);
        _deposit(alice, 0, s);
        _deposit(bob, 1, m);
        _deposit(carol, 2, e);
        uint256 draw = vault.drawable();
        vm.assume(draw > 0);
        vm.prank(originator);
        vault.drawdown(draw);
        _fund(originator, 100_000_000e6);
        assertEq(vault.totalNav(), vault.idleCash() + vault.deployed());

        uint256 loss = bound(lossSeed, 0, vault.deployed());
        vm.assume(loss == 0 || loss * 10_000 >= vault.deployed() * vault.MIN_LOSS_BPS());
        uint256 interest = bound(interestSeed, 0, 100_000e6);
        _submit(vault, _report(1, DAY1, interest, loss, 0));
        if (loss > 0) {
            vm.warp(block.timestamp + 1 hours);
            vault.realizeLoss();
        }
        assertEq(vault.totalNav(), vault.idleCash() + vault.deployed(), "nav == idle + deployed");
        assertGe(usd.balanceOf(address(vault)), vault.idleCash() + vault.yieldReserved() + vault.feesAccrued(), "solvent");
        // junior-first: senior is hurt only if equity and mezz are gone
        if (vault.trancheNav(0) < s) {
            assertEq(vault.trancheNav(1), 0);
            assertEq(vault.trancheNav(2), 0);
        }

        uint256 back = vault.deployed();
        if (back > 0) {
            vm.prank(originator);
            vault.returnCapital(back);
        }
        uint256 nav = vault.totalNav();
        assertEq(nav, s + m + e - vault.totalLossRealized() + vault.totalRestored(), "deposits minus unrestored losses");
        assertEq(_redeemAll(), nav, "sole holders redeem exactly their NAV");
    }

    function _redeemAll() internal returns (uint256 got) {
        address[3] memory holders = [alice, bob, carol];
        for (uint8 t = 0; t < 3; ++t) {
            if (vault.trancheNav(t) == 0) continue;
            uint256 shares = vault.sharesOf(t, holders[t]);
            vm.prank(holders[t]);
            got += vault.withdraw(t, shares);
        }
    }

    function testFuzz_deposit_redeemsAtNav(uint64 amountA, uint64 amountB) public {
        // two senior holders deposit before funding; both redeem in proportion to shares
        uint256 a = bound(amountA, 1e6, 300_000e6);
        uint256 b = bound(amountB, 1e6, 300_000e6);
        _deposit(alice, 0, a);
        _deposit(dave, 0, b);
        uint256 sh_alice_0 = vault.sharesOf(0, alice);
        vm.prank(alice);
        uint256 ga = vault.withdraw(0, sh_alice_0);
        uint256 sh_dave_0 = vault.sharesOf(0, dave);
        vm.prank(dave);
        uint256 gb = vault.withdraw(0, sh_dave_0);
        assertEq(ga, a);
        assertEq(gb, b);
    }
}
