// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {IPortfolioSeal} from "./IPortfolioSeal.sol";

/// @title PortfolioSeal
/// @notice A public, append-only log of nightly portfolio seals, one log per program (tenant).
///         Each seal is two Merkle roots and a few digests and counts (IPortfolioSeal). A loan's
///         holder of a proof file can show, against this contract alone, that the loan's record
///         was in the night's book exactly as sealed. A seal alone reveals nothing about any loan,
///         because every loan leaf carries a random salt kept offchain. A proof sent onchain makes
///         that loan's salt and record hash public.
/// @dev    Nothing is overwritten or removed. A correction to a night is a new seal for that day
///         with the next sequence number; seal() reads the latest and sealAt() any of them.
///         Publishing what the day's latest seal already carries reverts, so a retried job is
///         harmless. The owner registers tenants and rotates their keys; it cannot touch a seal.
///         The institution key, when set, co-signs the latest seal of a day with confirm().
contract PortfolioSeal is IPortfolioSeal, Ownable2Step {
    struct Keys {
        address publisher;
        address institution;
    }

    mapping(bytes32 tenant => Keys) private _keys;
    // Written through a storage reference in publish() and confirm(), which Slither does not follow.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 tenant => mapping(uint32 day => Seal[])) private _seals;

    error RenounceDisabled();

    constructor(address owner_) Ownable(owner_) {}

    // ------------------------------------------------------------------ tenants

    /// @notice Register a tenant or rotate its keys. institution may be zero (no co-signer).
    function setTenant(bytes32 tenant, address publisher, address institution) external onlyOwner {
        if (tenant == bytes32(0)) revert ZeroTenant();
        if (publisher == address(0)) revert ZeroAddress();
        _keys[tenant] = Keys({publisher: publisher, institution: institution});
        emit TenantSet(tenant, publisher, institution);
    }

    function publisherOf(bytes32 tenant) external view returns (address) {
        return _keys[tenant].publisher;
    }

    function institutionOf(bytes32 tenant) external view returns (address) {
        return _keys[tenant].institution;
    }

    /// @dev Without an owner no tenant could be added or have a lost key replaced.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ------------------------------------------------------------------ writes

    function publish(
        bytes32 tenant,
        uint32 day,
        bytes32 bookRoot,
        bytes32 receiptsRoot,
        bytes32 figuresDigest,
        bytes32 codeHash,
        uint32 bookCount,
        uint32 receiptCount
    ) external returns (uint32 seq) {
        address publisher = _keys[tenant].publisher;
        if (publisher == address(0) || msg.sender != publisher) revert NotPublisher(tenant);
        if (!_validDay(day)) revert BadDay(day);
        if (bookRoot == bytes32(0) || bookCount == 0) revert EmptyBook();
        if ((receiptsRoot == bytes32(0)) != (receiptCount == 0)) revert BadReceipts();
        if (figuresDigest == bytes32(0) || codeHash == bytes32(0)) revert ZeroValue();

        Seal[] storage list = _seals[tenant][day];
        uint256 n = list.length;
        if (n != 0) {
            Seal storage last = list[n - 1];
            if (
                last.bookRoot == bookRoot && last.receiptsRoot == receiptsRoot && last.figuresDigest == figuresDigest
                    && last.codeHash == codeHash && last.bookCount == bookCount && last.receiptCount == receiptCount
            ) revert AlreadySealed(tenant, day, last.seq);
        }
        seq = uint32(n);
        list.push(
            Seal({
                bookRoot: bookRoot,
                receiptsRoot: receiptsRoot,
                figuresDigest: figuresDigest,
                codeHash: codeHash,
                bookCount: bookCount,
                receiptCount: receiptCount,
                seq: seq,
                publishedAt: uint64(block.timestamp),
                confirmedBy: address(0),
                confirmedAt: 0
            })
        );
        _emitSealed(tenant, day, list[n]);
    }

    /// @notice The institution co-signs the day's latest seal, naming its sequence and the hash of every field it
    ///         reviewed, so a correction published before the confirmation lands is never co-signed by it. Once per
    ///         seal; a correction published after a confirmation needs its own.
    function confirm(bytes32 tenant, uint32 day, uint32 seq, bytes32 hash) external {
        address institution = _keys[tenant].institution;
        if (institution == address(0) || msg.sender != institution) revert NotInstitution(tenant);
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) revert NoSeal(tenant, day);
        Seal storage s = list[list.length - 1];
        if (s.seq != seq) revert NotLatestSeal(tenant, day, s.seq);
        if (_hash(s) != hash) revert WrongSealHash(tenant, day, s.seq);
        if (s.confirmedBy != address(0)) revert AlreadyConfirmed(tenant, day, s.seq);
        s.confirmedBy = msg.sender;
        s.confirmedAt = uint64(block.timestamp);
        emit Confirmed(tenant, day, s.seq, msg.sender);
    }

    // ------------------------------------------------------------------ reads

    function seal(bytes32 tenant, uint32 day) external view returns (Seal memory) {
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) revert NoSeal(tenant, day);
        return list[list.length - 1];
    }

    function sealAt(bytes32 tenant, uint32 day, uint32 seq) external view returns (Seal memory) {
        Seal[] storage list = _seals[tenant][day];
        if (seq >= list.length) revert NoSeal(tenant, day);
        return list[seq];
    }

    function sealCount(bytes32 tenant, uint32 day) external view returns (uint256) {
        return _seals[tenant][day].length;
    }

    function sealHash(bytes32 tenant, uint32 day, uint32 seq) external view returns (bytes32) {
        Seal[] storage list = _seals[tenant][day];
        if (seq >= list.length) revert NoSeal(tenant, day);
        return _hash(list[seq]);
    }

    function verifyLoan(bytes32 tenant, uint32 day, bytes32 salt, bytes32 recordHash, bytes32[] calldata proof)
        external
        view
        returns (bool)
    {
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) return false;
        return MerkleProof.verifyCalldata(proof, list[list.length - 1].bookRoot, leaf(tenant, day, salt, recordHash));
    }

    function verifyReceipt(
        bytes32 tenant,
        uint32 day,
        bytes32 receiptId,
        bytes32 receiptHash,
        bytes32[] calldata proof
    ) external view returns (bool) {
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) return false;
        bytes32 root = list[list.length - 1].receiptsRoot;
        if (root == bytes32(0)) return false;
        return MerkleProof.verifyCalldata(proof, root, leaf(tenant, day, receiptId, receiptHash));
    }

    /// @notice verifyLoan against a given sequence of the day (a proof made before a correction).
    function verifyLoanAt(
        bytes32 tenant,
        uint32 day,
        uint32 seq,
        bytes32 salt,
        bytes32 recordHash,
        bytes32[] calldata proof
    ) external view returns (bool) {
        Seal[] storage list = _seals[tenant][day];
        if (seq >= list.length) return false;
        return MerkleProof.verifyCalldata(proof, list[seq].bookRoot, leaf(tenant, day, salt, recordHash));
    }

    function verifyReceiptAt(
        bytes32 tenant,
        uint32 day,
        uint32 seq,
        bytes32 receiptId,
        bytes32 receiptHash,
        bytes32[] calldata proof
    ) external view returns (bool) {
        Seal[] storage list = _seals[tenant][day];
        if (seq >= list.length) return false;
        bytes32 root = list[seq].receiptsRoot;
        if (root == bytes32(0)) return false;
        return MerkleProof.verifyCalldata(proof, root, leaf(tenant, day, receiptId, receiptHash));
    }

    /// @notice The StandardMerkleTree leaf for [tenant, day, a, b] with encoding
    ///         ["bytes32","uint32","bytes32","bytes32"].
    function leaf(bytes32 tenant, uint32 day, bytes32 a, bytes32 b) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(tenant, day, a, b))));
    }

    // ------------------------------------------------------------------ internal

    function _emitSealed(bytes32 tenant, uint32 day, Seal storage s) private {
        emit Sealed(
            tenant,
            day,
            s.seq,
            s.bookRoot,
            s.receiptsRoot,
            s.figuresDigest,
            s.codeHash,
            s.bookCount,
            s.receiptCount,
            msg.sender
        );
    }

    function _hash(Seal storage s) private view returns (bytes32) {
        return keccak256(
            abi.encode(s.bookRoot, s.receiptsRoot, s.figuresDigest, s.codeHash, s.bookCount, s.receiptCount)
        );
    }

    function _validDay(uint32 day) private pure returns (bool) {
        uint32 y = day / 10_000;
        uint32 m = (day / 100) % 100;
        uint32 d = day % 100;
        if (y < 2000 || y > 2999 || m < 1 || m > 12 || d < 1) return false;
        if (m == 2) return d <= ((y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) ? 29 : 28);
        return d <= ((m == 4 || m == 6 || m == 9 || m == 11) ? 30 : 31);
    }
}
