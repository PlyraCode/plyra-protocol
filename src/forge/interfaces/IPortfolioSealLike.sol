// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @title IPortfolioSealLike
/// @notice The part of PortfolioSeal (src/attest) that ForgeVaultV2 reads. The seal must be on the pool's chain.
/// @dev    A seal is a day's commitment for a tenant. Only roots go onchain; borrower rows stay offchain.
///         Book leaves are OpenZeppelin StandardMerkleTree leaves of (bytes32 tenant, uint32 day,
///         bytes32 salt, bytes32 recordHash): keccak256(bytes.concat(keccak256(abi.encode(...)))).
///         `seal` returns the day's latest entry and reverts when the day has none.
interface IPortfolioSealLike {
    struct Seal {
        bytes32 bookRoot;
        bytes32 receiptsRoot;
        bytes32 figuresDigest;
        bytes32 codeHash;
        uint32 bookCount;
        uint32 receiptCount;
        uint32 seq;
        uint64 publishedAt;
        address confirmedBy;
        uint64 confirmedAt;
    }

    function seal(bytes32 tenant, uint32 day) external view returns (Seal memory);

    /// @return True when the leaf for (tenant, day, salt, recordHash) is in the day's latest bookRoot.
    function verifyLoan(bytes32 tenant, uint32 day, bytes32 salt, bytes32 recordHash, bytes32[] calldata proof)
        external
        view
        returns (bool);

    /// @return The key that publishes the tenant's seals (zero when the tenant is unknown).
    function publisherOf(bytes32 tenant) external view returns (address);

    /// @return The key that co-signs the tenant's seals (zero when it has none).
    function institutionOf(bytes32 tenant) external view returns (address);
}
