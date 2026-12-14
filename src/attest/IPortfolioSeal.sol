// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @title IPortfolioSeal
/// @notice Seal format v2. Each night a lender's portfolio is sealed as two Merkle roots: the book
///         root (one leaf per loan) and the receipts root (one leaf per agent receipt that day),
///         with the digest of the night's figures and a hash of the code and rules that ranked
///         it. Only hashes and counts live here; records stay with the program and leave it only
///         inside a proof file someone chooses to hand out.
/// @dev    Leaves are OpenZeppelin StandardMerkleTree leaves:
///         keccak256(bytes.concat(keccak256(abi.encode(tenant, day, a, b)))), where (a, b) is
///         (salt, recordHash) for a loan and (receiptId, receiptHash) for a receipt. tenant is
///         keccak256 of the program's slug ("demo", "tenant-a"); day is YYYYMMDD.
interface IPortfolioSeal {
    /// @dev All fields static, bookRoot first, so a caller may read word 0 of seal() as bookRoot.
    struct Seal {
        bytes32 bookRoot;
        bytes32 receiptsRoot; // zero when the day had no receipt
        bytes32 figuresDigest; // SHA-256 of the night's canonical portfolio figures
        bytes32 codeHash; // keccak256(abi.encode(string gitCommit, bytes32 rulesHash))
        uint32 bookCount;
        uint32 receiptCount;
        uint32 seq; // 0 for the night's first seal, then 1, 2 ... for each correction
        uint64 publishedAt;
        address confirmedBy; // the institution key that co-signed, zero until it does
        uint64 confirmedAt;
    }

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

    error ZeroTenant();
    error ZeroAddress();
    error NotPublisher(bytes32 tenant);
    error NotInstitution(bytes32 tenant);
    error BadDay(uint32 day);
    error EmptyBook();
    error BadReceipts();
    error ZeroValue();
    error AlreadySealed(bytes32 tenant, uint32 day, uint32 seq);
    error AlreadyConfirmed(bytes32 tenant, uint32 day, uint32 seq);
    error NotLatestSeal(bytes32 tenant, uint32 day, uint32 seq);
    error WrongSealHash(bytes32 tenant, uint32 day, uint32 seq);
    error NoSeal(bytes32 tenant, uint32 day);

    function publisherOf(bytes32 tenant) external view returns (address);
    function institutionOf(bytes32 tenant) external view returns (address);

    function publish(
        bytes32 tenant,
        uint32 day,
        bytes32 bookRoot,
        bytes32 receiptsRoot,
        bytes32 figuresDigest,
        bytes32 codeHash,
        uint32 bookCount,
        uint32 receiptCount
    ) external returns (uint32 seq);

    /// @notice The institution co-signs the day's latest seal, naming its sequence and the hash of every field it
    ///         reviewed (sealHash).
    function confirm(bytes32 tenant, uint32 day, uint32 seq, bytes32 sealHash) external;
    /// @notice The hash an institution names in confirm: keccak256 over the seal's roots, digests and counts.
    function sealHash(bytes32 tenant, uint32 day, uint32 seq) external view returns (bytes32);

    /// @notice The day's latest seal. Reverts NoSeal when the day has none.
    function seal(bytes32 tenant, uint32 day) external view returns (Seal memory);
    /// @notice Any seal of the day, by sequence. Reverts NoSeal when there is no such sequence.
    function sealAt(bytes32 tenant, uint32 day, uint32 seq) external view returns (Seal memory);
    function sealCount(bytes32 tenant, uint32 day) external view returns (uint256);

    /// @notice True when the loan leaf is in the day's latest book root. False when the day has no seal.
    function verifyLoan(bytes32 tenant, uint32 day, bytes32 salt, bytes32 recordHash, bytes32[] calldata proof)
        external
        view
        returns (bool);
    /// @notice True when the receipt leaf is in the day's latest receipts root. False when there is none.
    function verifyReceipt(
        bytes32 tenant,
        uint32 day,
        bytes32 receiptId,
        bytes32 receiptHash,
        bytes32[] calldata proof
    ) external view returns (bool);
}
