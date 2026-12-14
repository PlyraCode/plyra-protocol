// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {PortfolioSeal} from "../../src/attest/PortfolioSeal.sol";
import {IPortfolioSeal} from "../../src/attest/IPortfolioSeal.sol";

contract PortfolioSealTest is Test {
    PortfolioSeal internal ps;
    address internal owner = makeAddr("owner");
    address internal publisher = makeAddr("publisher");
    address internal institution = makeAddr("institution");
    address internal otherPublisher = makeAddr("otherPublisher");
    address internal stranger = makeAddr("stranger");

    bytes32 internal constant DEMO = keccak256("demo");
    bytes32 internal constant TENANT_A = keccak256("tenant-a");
    uint32 internal constant DAY = 20_261_003;

    bytes32 internal constant BOOK_A = keccak256("book a");
    bytes32 internal constant BOOK_B = keccak256("book b");
    bytes32 internal constant RCPT = keccak256("receipts");
    bytes32 internal constant FIG = keccak256("figures");
    bytes32 internal constant CODE = keccak256("code");

    string internal json;

    event TenantSet(bytes32 indexed tenant, address indexed publisher, address indexed institution);
    event Sealed(
        bytes32 indexed tenant,
        uint32 indexed day,
        uint32 seq,
        bytes32 bookRoot,
        bytes32 receiptsRoot,
        bytes32 figuresDigest,
        bytes32 codeHash,
        uint32 bookCount,
        uint32 receiptCount,
        address indexed publisher
    );
    event Confirmed(bytes32 indexed tenant, uint32 indexed day, uint32 seq, address indexed institution);

    function setUp() public {
        ps = new PortfolioSeal(owner);
        vm.startPrank(owner);
        ps.setTenant(DEMO, publisher, institution);
        ps.setTenant(TENANT_A, otherPublisher, address(0));
        vm.stopPrank();
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/attest/fixtures/seal-v2.json"));
    }

    function _publishA() internal returns (uint32) {
        vm.prank(publisher);
        return ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, CODE, 5, 3);
    }

    // ------------------------------------------------------------------ tenants and access

    function test_tenantRegistry() public {
        assertEq(ps.owner(), owner);
        assertEq(ps.publisherOf(DEMO), publisher);
        assertEq(ps.institutionOf(DEMO), institution);
        assertEq(ps.publisherOf(TENANT_A), otherPublisher);
        assertEq(ps.institutionOf(TENANT_A), address(0));
        assertEq(ps.publisherOf(keccak256("nobody")), address(0));

        bytes32 t = keccak256("next");
        vm.expectEmit(true, true, true, true);
        emit TenantSet(t, stranger, address(0));
        vm.prank(owner);
        ps.setTenant(t, stranger, address(0));
        assertEq(ps.publisherOf(t), stranger);
    }

    function test_onlyOwnerSetsTenants() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vm.prank(stranger);
        ps.setTenant(DEMO, stranger, stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, publisher));
        vm.prank(publisher);
        ps.setTenant(DEMO, publisher, publisher);

        vm.startPrank(owner);
        vm.expectRevert(IPortfolioSeal.ZeroTenant.selector);
        ps.setTenant(bytes32(0), publisher, institution);
        vm.expectRevert(IPortfolioSeal.ZeroAddress.selector);
        ps.setTenant(DEMO, address(0), institution);
        vm.stopPrank();
    }

    function test_ownerRotatesPublisherAndInstitution() public {
        _publishA();
        address nextPub = makeAddr("nextPub");
        address nextInst = makeAddr("nextInst");
        vm.prank(owner);
        ps.setTenant(DEMO, nextPub, nextInst);

        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotPublisher.selector, DEMO));
        vm.prank(publisher);
        ps.publish(DEMO, DAY, BOOK_B, RCPT, FIG, CODE, 5, 3);
        vm.prank(nextPub);
        assertEq(ps.publish(DEMO, DAY, BOOK_B, RCPT, FIG, CODE, 5, 3), 1);

        uint32 seq1 = uint32(ps.sealCount(DEMO, DAY) - 1);
        bytes32 hash1 = ps.sealHash(DEMO, DAY, seq1);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotInstitution.selector, DEMO));
        vm.prank(institution);
        ps.confirm(DEMO, DAY, seq1, hash1);
        uint32 seq2 = uint32(ps.sealCount(DEMO, DAY) - 1);
        bytes32 hash2 = ps.sealHash(DEMO, DAY, seq2);
        vm.prank(nextInst);
        ps.confirm(DEMO, DAY, seq2, hash2);
        // The rotation did not touch the first seal.
        assertEq(ps.sealAt(DEMO, DAY, 0).bookRoot, BOOK_A);
    }

    function test_onlyTheTenantsPublisher() public {
        address[4] memory nope = [stranger, owner, institution, otherPublisher];
        for (uint256 i; i < nope.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotPublisher.selector, DEMO));
            vm.prank(nope[i]);
            ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, CODE, 5, 3);
        }
        // An unregistered tenant has no publisher, not even address(0).
        bytes32 none = keccak256("none");
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotPublisher.selector, none));
        vm.prank(address(0));
        ps.publish(none, DAY, BOOK_A, RCPT, FIG, CODE, 5, 3);
    }

    function test_ownershipIsTwoStepAndNeverRenounced() public {
        vm.expectRevert(PortfolioSeal.RenounceDisabled.selector);
        vm.prank(owner);
        ps.renounceOwnership();

        address next = makeAddr("nextOwner");
        vm.prank(owner);
        ps.transferOwnership(next);
        assertEq(ps.owner(), owner);
        vm.prank(next);
        ps.acceptOwnership();
        assertEq(ps.owner(), next);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        ps.setTenant(DEMO, owner, owner);
    }

    // ------------------------------------------------------------------ publish

    function test_publishAndReadBack() public {
        vm.expectEmit(true, true, true, true);
        emit Sealed(DEMO, DAY, 0, BOOK_A, RCPT, FIG, CODE, 5, 3, publisher);
        assertEq(_publishA(), 0);

        IPortfolioSeal.Seal memory s = ps.seal(DEMO, DAY);
        assertEq(s.bookRoot, BOOK_A);
        assertEq(s.receiptsRoot, RCPT);
        assertEq(s.figuresDigest, FIG);
        assertEq(s.codeHash, CODE);
        assertEq(s.bookCount, 5);
        assertEq(s.receiptCount, 3);
        assertEq(s.seq, 0);
        assertEq(s.publishedAt, uint64(block.timestamp));
        assertEq(s.confirmedBy, address(0));
        assertEq(s.confirmedAt, 0);
        assertEq(ps.sealCount(DEMO, DAY), 1);
        assertEq(ps.sealCount(TENANT_A, DAY), 0);
    }

    function test_bookRootIsWordZeroOfSeal() public {
        _publishA();
        (bool ok, bytes memory ret) = address(ps).staticcall(abi.encodeCall(ps.seal, (DEMO, DAY)));
        assertTrue(ok);
        assertEq(ret.length, 10 * 32);
        bytes32 word0;
        assembly {
            word0 := mload(add(ret, 32))
        }
        assertEq(word0, BOOK_A);
    }

    function test_rejectsBadInput() public {
        vm.startPrank(publisher);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.BadDay.selector, uint32(20_261_302)));
        ps.publish(DEMO, 20_261_302, BOOK_A, RCPT, FIG, CODE, 5, 3);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.BadDay.selector, uint32(1003)));
        ps.publish(DEMO, 1003, BOOK_A, RCPT, FIG, CODE, 5, 3);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.BadDay.selector, uint32(20_261_000)));
        ps.publish(DEMO, 20_261_000, BOOK_A, RCPT, FIG, CODE, 5, 3);
        vm.expectRevert(IPortfolioSeal.EmptyBook.selector);
        ps.publish(DEMO, DAY, bytes32(0), RCPT, FIG, CODE, 5, 3);
        vm.expectRevert(IPortfolioSeal.EmptyBook.selector);
        ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, CODE, 0, 3);
        vm.expectRevert(IPortfolioSeal.BadReceipts.selector);
        ps.publish(DEMO, DAY, BOOK_A, bytes32(0), FIG, CODE, 5, 3);
        vm.expectRevert(IPortfolioSeal.BadReceipts.selector);
        ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, CODE, 5, 0);
        vm.expectRevert(IPortfolioSeal.ZeroValue.selector);
        ps.publish(DEMO, DAY, BOOK_A, RCPT, bytes32(0), CODE, 5, 3);
        vm.expectRevert(IPortfolioSeal.ZeroValue.selector);
        ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, bytes32(0), 5, 3);
        // A day with no receipt is fine: zero root and zero count together.
        assertEq(ps.publish(DEMO, DAY, BOOK_A, bytes32(0), FIG, CODE, 5, 0), 0);
        vm.stopPrank();
        assertEq(ps.sealCount(DEMO, DAY), 1);
    }

    function test_sameSealTwiceReverts() public {
        _publishA();
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.AlreadySealed.selector, DEMO, DAY, uint32(0)));
        _publishA();
        // Any field that differs is a correction, not a repeat.
        vm.prank(publisher);
        assertEq(ps.publish(DEMO, DAY, BOOK_A, RCPT, FIG, CODE, 5, 4), 1);
    }

    function test_correctionAppendsAndKeepsHistory() public {
        _publishA();
        vm.prank(publisher);
        assertEq(ps.publish(DEMO, DAY, BOOK_B, bytes32(0), FIG, CODE, 6, 0), 1);
        // Back to A is allowed too: only a repeat of the latest is refused.
        assertEq(_publishA(), 2);

        assertEq(ps.sealCount(DEMO, DAY), 3);
        assertEq(ps.seal(DEMO, DAY).seq, 2);
        assertEq(ps.seal(DEMO, DAY).bookRoot, BOOK_A);
        IPortfolioSeal.Seal memory mid = ps.sealAt(DEMO, DAY, 1);
        assertEq(mid.bookRoot, BOOK_B);
        assertEq(mid.receiptsRoot, bytes32(0));
        assertEq(mid.bookCount, 6);
        assertEq(ps.sealAt(DEMO, DAY, 0).bookRoot, BOOK_A);
        // Another day and another tenant are untouched.
        assertEq(ps.sealCount(DEMO, DAY + 1), 0);
        assertEq(ps.sealCount(TENANT_A, DAY), 0);
    }

    function test_readsRevertOnMissingSeal() public {
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NoSeal.selector, DEMO, DAY));
        ps.seal(DEMO, DAY);
        _publishA();
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NoSeal.selector, DEMO, DAY));
        ps.sealAt(DEMO, DAY, 1);
    }

    // ------------------------------------------------------------------ confirm

    function test_institutionConfirmsTheLatestOnce() public {
        _publishA();
        vm.warp(block.timestamp + 3600);
        vm.expectEmit(true, true, true, true);
        emit Confirmed(DEMO, DAY, 0, institution);
        uint32 seq3 = uint32(ps.sealCount(DEMO, DAY) - 1);
        bytes32 hash3 = ps.sealHash(DEMO, DAY, seq3);
        vm.prank(institution);
        ps.confirm(DEMO, DAY, seq3, hash3);
        IPortfolioSeal.Seal memory s = ps.seal(DEMO, DAY);
        assertEq(s.confirmedBy, institution);
        assertEq(s.confirmedAt, uint64(block.timestamp));
        // The confirmation adds a co-signature and changes nothing else.
        assertEq(s.bookRoot, BOOK_A);
        assertEq(s.publishedAt, uint64(block.timestamp - 3600));

        uint32 seq4 = uint32(ps.sealCount(DEMO, DAY) - 1);
        bytes32 hash4 = ps.sealHash(DEMO, DAY, seq4);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.AlreadyConfirmed.selector, DEMO, DAY, uint32(0)));
        vm.prank(institution);
        ps.confirm(DEMO, DAY, seq4, hash4);

        // A correction needs its own confirmation; the first keeps its own.
        vm.prank(publisher);
        ps.publish(DEMO, DAY, BOOK_B, RCPT, FIG, CODE, 5, 3);
        assertEq(ps.seal(DEMO, DAY).confirmedBy, address(0));
        uint32 seq5 = uint32(ps.sealCount(DEMO, DAY) - 1);
        bytes32 hash5 = ps.sealHash(DEMO, DAY, seq5);
        vm.prank(institution);
        ps.confirm(DEMO, DAY, seq5, hash5);
        assertEq(ps.seal(DEMO, DAY).confirmedBy, institution);
        assertEq(ps.sealAt(DEMO, DAY, 0).confirmedBy, institution);
    }

    function test_confirmNamesTheBookItCoSigns() public {
        _publishA();
        vm.prank(publisher);
        ps.publish(DEMO, DAY, BOOK_B, RCPT, FIG, CODE, 5, 3); // swapped before the institution signs
        bytes32 ps0Hash = ps.sealHash(DEMO, DAY, 0);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotLatestSeal.selector, DEMO, DAY, uint32(1)));
        vm.prank(institution);
        ps.confirm(DEMO, DAY, 0, ps0Hash);
        assertEq(ps.seal(DEMO, DAY).confirmedBy, address(0));
    }

    /// @dev Hexens PLYRA1-1: a correction with the same book but other receipts, figures, code hash or counts lands
    ///      before the institution's confirmation of the seal it reviewed.
    function test_PLYRA1_1_aConfirmationNamesTheWholeSealItReviewed() public {
        _publishA();
        bytes32 reviewed = ps.sealHash(DEMO, DAY, 0);
        vm.prank(publisher);
        ps.publish(DEMO, DAY, BOOK_A, keccak256("other receipts"), keccak256("other figures"), CODE, 5, 4);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotLatestSeal.selector, DEMO, DAY, uint32(1)));
        vm.prank(institution);
        ps.confirm(DEMO, DAY, 0, reviewed);
        assertEq(ps.seal(DEMO, DAY).confirmedBy, address(0), "the correction stays unconfirmed");

        // Naming the correction's sequence with the reviewed seal's hash fails too.
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.WrongSealHash.selector, DEMO, DAY, uint32(1)));
        vm.prank(institution);
        ps.confirm(DEMO, DAY, 1, reviewed);
        // The correction's own hash confirms it.
        bytes32 correction = ps.sealHash(DEMO, DAY, 1);
        vm.prank(institution);
        ps.confirm(DEMO, DAY, 1, correction);
        assertEq(ps.seal(DEMO, DAY).confirmedBy, institution);
        assertEq(ps.sealAt(DEMO, DAY, 0).confirmedBy, address(0));
    }

    function test_onlyTheInstitutionConfirms() public {
        _publishA();
        address[3] memory nope = [stranger, owner, publisher];
        for (uint256 i; i < nope.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotInstitution.selector, DEMO));
            vm.prank(nope[i]);
            ps.confirm(DEMO, DAY, 0, bytes32(0));
        }
        // A tenant with no institution key has no co-signer at all.
        vm.prank(otherPublisher);
        ps.publish(TENANT_A, DAY, BOOK_A, RCPT, FIG, CODE, 5, 3);
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NotInstitution.selector, TENANT_A));
        vm.prank(address(0));
        ps.confirm(TENANT_A, DAY, 0, bytes32(0));
        // Nothing to confirm on a day with no seal.
        vm.expectRevert(abi.encodeWithSelector(IPortfolioSeal.NoSeal.selector, DEMO, DAY + 1));
        vm.prank(institution);
        ps.confirm(DEMO, DAY + 1, 0, bytes32(0));
    }

    // ------------------------------------------------------------------ the cross-language vector

    function _loan(uint256 i) internal view returns (bytes32 salt, bytes32 rh, bytes32[] memory proof) {
        string memory k = string.concat(".loans[", vm.toString(i), "]");
        salt = vm.parseJsonBytes32(json, string.concat(k, ".salt"));
        rh = vm.parseJsonBytes32(json, string.concat(k, ".recordHash"));
        proof = vm.parseJsonBytes32Array(json, string.concat(k, ".proof"));
    }

    function _receipt(uint256 i) internal view returns (bytes32 id, bytes32 rh, bytes32[] memory proof) {
        string memory k = string.concat(".receipts[", vm.toString(i), "]");
        id = vm.parseJsonBytes32(json, string.concat(k, ".receiptId"));
        rh = vm.parseJsonBytes32(json, string.concat(k, ".receiptHash"));
        proof = vm.parseJsonBytes32Array(json, string.concat(k, ".proof"));
    }

    function _publishFixture() internal returns (bytes32 tenant, uint32 day, bytes32 bookRoot, bytes32 receiptsRoot) {
        tenant = vm.parseJsonBytes32(json, ".tenant");
        day = uint32(vm.parseJsonUint(json, ".day"));
        bookRoot = vm.parseJsonBytes32(json, ".bookRoot");
        receiptsRoot = vm.parseJsonBytes32(json, ".receiptsRoot");
        vm.prank(publisher);
        ps.publish(
            tenant,
            day,
            bookRoot,
            receiptsRoot,
            FIG,
            CODE,
            uint32(vm.parseJsonUint(json, ".loanCount")),
            uint32(vm.parseJsonUint(json, ".receiptCount"))
        );
    }

    function test_fixtureKeysMatchSolidity() public view {
        assertEq(vm.parseJsonBytes32(json, ".tenant"), DEMO);
        assertEq(keccak256(bytes(vm.parseJsonString(json, ".tenantSlug"))), DEMO);
        // recordHash is SHA-256 of the canonical JSON bytes; Solidity's sha256 agrees.
        uint256 n = vm.parseJsonUint(json, ".loanCount");
        for (uint256 i; i < n; i++) {
            string memory k = string.concat(".loans[", vm.toString(i), "]");
            bytes memory canonical = bytes(vm.parseJsonString(json, string.concat(k, ".canonical")));
            assertEq(sha256(canonical), vm.parseJsonBytes32(json, string.concat(k, ".recordHash")));
        }
        assertEq(
            sha256(bytes(vm.parseJsonString(json, ".loans[0].canonical"))),
            vm.parseJsonBytes32(json, ".sha256OfCanonical0")
        );
        // codeHash = keccak256(abi.encode(string commit, bytes32 rulesHash)).
        assertEq(
            keccak256(
                abi.encode(
                    vm.parseJsonString(json, ".codeHash.commit"), vm.parseJsonBytes32(json, ".codeHash.rulesHash")
                )
            ),
            vm.parseJsonBytes32(json, ".codeHash.codeHash")
        );
        // A receipt id is the uuid's 16 bytes, left-padded.
        (bytes32 id,,) = _receipt(0);
        assertLt(uint256(id), 1 << 128);
        assertEq(id, bytes32(uint256(0x0b9f6c1e1d2a4c559e0f8a7b6c5d4e3f)));
    }

    function test_fixtureProofsVerifyWithOpenZeppelin() public view {
        bytes32 tenant = vm.parseJsonBytes32(json, ".tenant");
        uint32 day = uint32(vm.parseJsonUint(json, ".day"));
        bytes32 bookRoot = vm.parseJsonBytes32(json, ".bookRoot");
        for (uint256 i; i < vm.parseJsonUint(json, ".loanCount"); i++) {
            (bytes32 salt, bytes32 rh, bytes32[] memory proof) = _loan(i);
            assertTrue(MerkleProof.verify(proof, bookRoot, ps.leaf(tenant, day, salt, rh)));
        }
    }

    function test_fixtureLoansVerifyOnchain() public {
        (bytes32 tenant, uint32 day,,) = _publishFixture();
        uint256 n = vm.parseJsonUint(json, ".loanCount");
        for (uint256 i; i < n; i++) {
            (bytes32 salt, bytes32 rh, bytes32[] memory proof) = _loan(i);
            assertTrue(ps.verifyLoan(tenant, day, salt, rh, proof), "loan proof");
            assertTrue(ps.verifyLoanAt(tenant, day, 0, salt, rh, proof), "loan proof at seq 0");
        }
    }

    function test_fixtureLoanTamperingFails() public {
        (bytes32 tenant, uint32 day,,) = _publishFixture();
        (bytes32 salt, bytes32 rh, bytes32[] memory proof) = _loan(1);
        (bytes32 otherSalt, bytes32 otherRh,) = _loan(2);
        // One field of the record changed changes its hash.
        assertFalse(ps.verifyLoan(tenant, day, salt, sha256("{\"day\":20261003,\"id\":10}"), proof));
        assertFalse(ps.verifyLoan(tenant, day, salt, otherRh, proof));
        assertFalse(ps.verifyLoan(tenant, day, otherSalt, rh, proof));
        assertFalse(ps.verifyLoan(TENANT_A, day, salt, rh, proof));
        assertFalse(ps.verifyLoan(tenant, day + 1, salt, rh, proof));
        // A proof with one sibling flipped, cut short, or empty.
        bytes32[] memory bad = new bytes32[](proof.length);
        for (uint256 i; i < proof.length; i++) {
            bad[i] = proof[i];
        }
        bad[0] = bad[0] ^ bytes32(uint256(1));
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, bad));
        bytes32[] memory short = new bytes32[](proof.length - 1);
        for (uint256 i; i < short.length; i++) {
            short[i] = proof[i];
        }
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, short));
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, new bytes32[](0)));
        // A loan leaf is not a receipt.
        assertFalse(ps.verifyReceipt(tenant, day, salt, rh, proof));
    }

    function test_fixtureReceiptsVerifyOnchain() public {
        (bytes32 tenant, uint32 day,,) = _publishFixture();
        uint256 n = vm.parseJsonUint(json, ".receiptCount");
        for (uint256 i; i < n; i++) {
            (bytes32 id, bytes32 rh, bytes32[] memory proof) = _receipt(i);
            assertTrue(ps.verifyReceipt(tenant, day, id, rh, proof), "receipt proof");
            assertTrue(ps.verifyReceiptAt(tenant, day, 0, id, rh, proof), "receipt proof at seq 0");
            assertFalse(ps.verifyReceipt(tenant, day, id, keccak256(abi.encode(rh)), proof));
            assertFalse(ps.verifyLoan(tenant, day, id, rh, proof));
        }
    }

    function test_fixtureSingleLeafHasEmptyProof() public {
        bytes32 tenant = vm.parseJsonBytes32(json, ".tenant");
        uint32 day = uint32(vm.parseJsonUint(json, ".day"));
        (bytes32 id, bytes32 rh,) = _receipt(0);
        vm.prank(publisher);
        ps.publish(tenant, day, BOOK_A, vm.parseJsonBytes32(json, ".singleReceiptRoot"), FIG, CODE, 5, 1);
        assertTrue(ps.verifyReceipt(tenant, day, id, rh, new bytes32[](0)));
        (bytes32 id1, bytes32 rh1,) = _receipt(1);
        assertFalse(ps.verifyReceipt(tenant, day, id1, rh1, new bytes32[](0)));
    }

    function test_noSealOrNoReceiptsVerifiesNothing() public {
        bytes32 tenant = vm.parseJsonBytes32(json, ".tenant");
        uint32 day = uint32(vm.parseJsonUint(json, ".day"));
        (bytes32 salt, bytes32 rh, bytes32[] memory proof) = _loan(0);
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, proof));
        assertFalse(ps.verifyLoanAt(tenant, day, 0, salt, rh, proof));
        (bytes32 id, bytes32 rrh, bytes32[] memory rproof) = _receipt(0);
        vm.prank(publisher);
        ps.publish(tenant, day, vm.parseJsonBytes32(json, ".bookRoot"), bytes32(0), FIG, CODE, 5, 0);
        assertTrue(ps.verifyLoan(tenant, day, salt, rh, proof));
        assertFalse(ps.verifyReceipt(tenant, day, id, rrh, rproof));
        assertFalse(ps.verifyReceiptAt(tenant, day, 0, id, rrh, rproof));
        assertFalse(ps.verifyReceiptAt(tenant, day, 7, id, rrh, rproof));
    }

    function test_correctionRetiresOldProofsButKeepsThemCheckable() public {
        (bytes32 tenant, uint32 day,,) = _publishFixture();
        (bytes32 salt, bytes32 rh, bytes32[] memory proof) = _loan(3);
        vm.prank(publisher);
        ps.publish(tenant, day, BOOK_B, bytes32(0), FIG, CODE, 5, 0);
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, proof));
        assertTrue(ps.verifyLoanAt(tenant, day, 0, salt, rh, proof));
        assertFalse(ps.verifyLoanAt(tenant, day, 1, salt, rh, proof));
        assertFalse(ps.verifyLoanAt(tenant, day, 2, salt, rh, proof));
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_publishAnyValidDay(uint16 y, uint8 m, uint8 d, bytes32 root, uint32 count) public {
        vm.assume(root != bytes32(0) && count != 0);
        uint32 day = uint32(bound(y, 2000, 2999)) * 10_000 + uint32(bound(m, 1, 12)) * 100 + uint32(bound(d, 1, 28));
        vm.prank(publisher);
        ps.publish(DEMO, day, root, bytes32(0), FIG, CODE, count, 0);
        assertEq(ps.seal(DEMO, day).bookRoot, root);
        assertEq(ps.seal(DEMO, day).bookCount, count);
    }

    function testFuzz_wrongRecordNeverVerifies(bytes32 rh) public {
        (bytes32 tenant, uint32 day,,) = _publishFixture();
        (bytes32 salt, bytes32 good, bytes32[] memory proof) = _loan(0);
        vm.assume(rh != good);
        assertFalse(ps.verifyLoan(tenant, day, salt, rh, proof));
    }
}
