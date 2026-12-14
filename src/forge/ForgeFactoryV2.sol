// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ForgeVaultV2} from "./ForgeVaultV2.sol";
import {IPortfolioSealLike} from "./interfaces/IPortfolioSealLike.sol";

/// @title ForgeVaultV2Deployer
/// @notice Holds ForgeVaultV2's creation code so the factory stays under the contract size limit.
///         Only the factory that created it can deploy through it.
contract ForgeVaultV2Deployer {
    address public immutable factory;

    error NotFactory();

    constructor() {
        factory = msg.sender;
    }

    /// @param args abi.encode(ForgeVaultV2.Config): passed through undecoded, which keeps this contract under the
    ///             size limit. A failed constructor's revert comes back as it was.
    function deploy(bytes calldata args) external returns (address pool) {
        if (msg.sender != factory) revert NotFactory();
        bytes memory code = bytes.concat(type(ForgeVaultV2).creationCode, args);
        assembly ("memory-safe") {
            pool := create(0, add(code, 0x20), mload(code))
            if iszero(pool) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }
}

/// @title ForgeFactoryV2
/// @notice Creates ForgeVaultV2 pools from sealed portfolios.
/// @dev    Only the owner or the tenant's publisher can create a pool, and a loan backs one pool, ever. Guardian, treasury, protocol fee and minimum loss timelock are fixed at deploy; a change is a new
///         factory. A pool can cite only a seal contract the owner approved, and only a tenant that has a publisher
///         (otherwise no performance report could ever be accepted). The pool's asset, guardian, treasury,
///         protocol fee and minimum loss timelock come from the factory, not from the caller. The caller
///         names the originator; the originator controls drawdowns, so investors read it on the pool page.
contract ForgeFactoryV2 {
    struct CreatePoolParams {
        address originator;
        address seal;
        bytes32 tenant;
        uint32 sealDay;
        string poolLabel;
        uint256 capacity;
        uint16[3] allocationBps;
        uint32[3] aprBps;
        uint64 lossTimelock;
    }

    uint256 private constant MAX_APR_BPS = 100_000;
    uint64 private constant MIN_LOSS_TIMELOCK = 60;
    uint64 private constant MAX_LOSS_TIMELOCK = 30 days;
    uint256 private constant MAX_CAPACITY = type(uint128).max; // keeps a pool's deposit and coupon arithmetic in range

    address public owner;
    address public pendingOwner;
    address public immutable asset;
    ForgeVaultV2Deployer public immutable deployer;
    address public immutable guardian;
    address public immutable treasury;
    uint16 public immutable protocolFeeBps;
    uint64 public immutable minLossTimelock;

    address[] private _pools;
    mapping(address pool => bool) public isPool;
    mapping(address seal => bool) public approvedSeal;
    mapping(address seal => mapping(bytes32 tenant => mapping(bytes32 salt => address pool))) public poolOfLoan;

    event PoolCreated(
        uint256 indexed poolId,
        address indexed pool,
        address indexed originator,
        address seal,
        bytes32 tenant,
        uint32 sealDay,
        bytes32 tapeRoot,
        uint32 loanCount,
        string poolLabel
    );
    event SealApproved(address indexed seal, bool approved);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error ZeroAddress();
    error NotPoolCreator();
    error LoanAlreadyInPool(uint256 index, address pool);
    error SealNotApproved(address seal);
    error NoPublisher(bytes32 tenant);
    error TimelockTooShort(uint64 minimum);
    error BadFee(uint16 feeBps);
    error BadCapacity();
    error BadTimelock(uint64 seconds_);
    error AllocationOutOfBand(uint8 tranche, uint256 allocationBps, uint256 min, uint256 max);
    error AllocationSum(uint256 sum);
    error AprOutOfBand(uint8 tranche, uint256 aprBps);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address asset_, address guardian_, address treasury_, uint16 protocolFeeBps_, uint64 minLossTimelock_) {
        if (asset_ == address(0) || guardian_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        if (protocolFeeBps_ > 1000) revert BadFee(protocolFeeBps_);
        if (minLossTimelock_ < MIN_LOSS_TIMELOCK || minLossTimelock_ > MAX_LOSS_TIMELOCK) {
            revert BadTimelock(minLossTimelock_);
        }
        owner = msg.sender;
        deployer = new ForgeVaultV2Deployer();
        asset = asset_;
        guardian = guardian_;
        treasury = treasury_;
        protocolFeeBps = protocolFeeBps_;
        minLossTimelock = minLossTimelock_;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    /// @notice Deploy a pool whose loans are proven, one by one, against the tenant's seal for `sealDay`.
    /// @param loans One proof per loan, leaves strictly ascending. The pool computes its tape root from them.
    // The only external calls are to this factory's own deployer and the new vault, and the vault only
    // staticcalls the approved seal; nothing can re-enter before the registry write.
    // slither-disable-next-line reentrancy-benign,reentrancy-events
    function createPool(CreatePoolParams calldata p, ForgeVaultV2.LoanProof[] calldata loans)
        external
        returns (address pool)
    {
        if (p.originator == address(0)) revert ZeroAddress();
        if (!approvedSeal[p.seal]) revert SealNotApproved(p.seal);
        address publisher = IPortfolioSealLike(p.seal).publisherOf(p.tenant);
        if (publisher == address(0)) revert NoPublisher(p.tenant);
        if (msg.sender != owner && msg.sender != publisher) revert NotPoolCreator();
        if (p.lossTimelock < minLossTimelock) revert TimelockTooShort(minLossTimelock);
        if (p.lossTimelock > MAX_LOSS_TIMELOCK) revert BadTimelock(p.lossTimelock);
        if (p.capacity == 0 || p.capacity > MAX_CAPACITY) revert BadCapacity();
        _checkTerms(p.allocationBps, p.aprBps);

        ForgeVaultV2 vault = _deploy(p);
        vault.bindTape(loans);
        pool = address(vault);
        for (uint256 i = 0; i < loans.length; ++i) {
            address taken = poolOfLoan[p.seal][p.tenant][loans[i].salt];
            if (taken != address(0)) revert LoanAlreadyInPool(i, taken);
            poolOfLoan[p.seal][p.tenant][loans[i].salt] = pool;
        }
        uint256 poolId = _pools.length;
        _pools.push(pool);
        isPool[pool] = true;
        emit PoolCreated(
            poolId, pool, p.originator, p.seal, p.tenant, p.sealDay, vault.tapeRoot(), vault.loanCount(), p.poolLabel
        );
    }

    function _deploy(CreatePoolParams calldata p) private returns (ForgeVaultV2) {
        ForgeVaultV2.Config memory c = ForgeVaultV2.Config({
            factory: address(this),
            originator: p.originator,
            guardian: guardian,
            treasury: treasury,
            asset: asset,
            seal: p.seal,
            tenant: p.tenant,
            sealDay: p.sealDay,
            capacity: p.capacity,
            allocationBps: p.allocationBps,
            aprBps: p.aprBps,
            lossTimelock: p.lossTimelock,
            protocolFeeBps: protocolFeeBps
        });
        return ForgeVaultV2(deployer.deploy(abi.encode(c)));
    }

    function _checkTerms(uint16[3] memory alloc, uint32[3] memory apr) private pure {
        uint16[3] memory minB = [uint16(5000), uint16(1000), uint16(500)];
        uint16[3] memory maxB = [uint16(8500), uint16(3500), uint16(2000)];
        uint256 sum = 0;
        for (uint8 i = 0; i < 3; ++i) {
            if (alloc[i] < minB[i] || alloc[i] > maxB[i]) {
                revert AllocationOutOfBand(i, alloc[i], minB[i], maxB[i]);
            }
            if (apr[i] == 0 || apr[i] > MAX_APR_BPS) revert AprOutOfBand(i, apr[i]);
            sum += alloc[i];
        }
        if (sum != 10_000) revert AllocationSum(sum);
    }

    function poolCount() external view returns (uint256) {
        return _pools.length;
    }

    function pools(uint256 poolId) external view returns (address) {
        return _pools[poolId];
    }

    // --- Admin ---

    function setSealApproved(address seal, bool approved) external onlyOwner {
        if (seal == address(0)) revert ZeroAddress();
        approvedSeal[seal] = approved;
        emit SealApproved(seal, approved);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }
}
