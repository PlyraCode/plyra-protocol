// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {IPortfolioSealLike} from "../forge/interfaces/IPortfolioSealLike.sol";

/// @title MockPortfolioSeal
/// @notice A stand-in with PortfolioSeal's read interface, for protocol tests and for a Fuji test run made
///         before PortfolioSeal itself was deployed. It is a mock: one owner sets tenants, a tenant's publisher
///         appends seals. Same leaf encoding, same `seal` struct, same `verifyLoan` and `publisherOf`.
contract MockPortfolioSeal is IPortfolioSealLike {
    address public immutable owner;

    mapping(bytes32 tenant => address publisher) public override publisherOf;
    mapping(bytes32 tenant => address institution) public override institutionOf;
    mapping(bytes32 tenant => mapping(uint32 day => Seal[])) private _seals;

    event TenantSet(bytes32 indexed tenant, address indexed publisher, address indexed institution);
    event Sealed(bytes32 indexed tenant, uint32 indexed day, uint32 seq, bytes32 bookRoot, bytes32 receiptsRoot);

    error NotOwner();
    error NotPublisher();
    error NoSeal(bytes32 tenant, uint32 day);
    error ZeroRoot();

    constructor(address owner_) {
        owner = owner_;
    }

    function setTenant(bytes32 tenant, address publisher, address institution) external {
        if (msg.sender != owner) revert NotOwner();
        publisherOf[tenant] = publisher;
        institutionOf[tenant] = institution;
        emit TenantSet(tenant, publisher, institution);
    }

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
        if (msg.sender != publisherOf[tenant] || msg.sender == address(0)) revert NotPublisher();
        if (bookRoot == bytes32(0)) revert ZeroRoot();
        Seal[] storage list = _seals[tenant][day];
        seq = uint32(list.length);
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
        emit Sealed(tenant, day, seq, bookRoot, receiptsRoot);
    }

    function sealCount(bytes32 tenant, uint32 day) external view returns (uint256) {
        return _seals[tenant][day].length;
    }

    function seal(bytes32 tenant, uint32 day) public view override returns (Seal memory) {
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) revert NoSeal(tenant, day);
        return list[list.length - 1];
    }

    function verifyLoan(bytes32 tenant, uint32 day, bytes32 salt, bytes32 recordHash, bytes32[] calldata proof)
        external
        view
        override
        returns (bool)
    {
        Seal[] storage list = _seals[tenant][day];
        if (list.length == 0) return false;
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(tenant, day, salt, recordHash))));
        return MerkleProof.verifyCalldata(proof, list[list.length - 1].bookRoot, leaf);
    }
}
