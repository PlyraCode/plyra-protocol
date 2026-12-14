// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";
import {TestDollar} from "../../../src/forge/TestDollar.sol";
import {MockPortfolioSeal} from "../../../src/mocks/MockPortfolioSeal.sol";

/// @notice OpenZeppelin tree layout (StandardMerkleTree once leaves are hashed, SimpleMerkleTree over
///         bytes32 leaves): sorted leaves fill the tail of a (2n - 1) array; node i hashes 2i+1 and 2i+2.
library MerkleTestLib {
    function sortAsc(bytes32[] memory a) internal pure returns (bytes32[] memory s) {
        s = new bytes32[](a.length);
        for (uint256 i = 0; i < a.length; ++i) {
            s[i] = a[i];
        }
        for (uint256 i = 1; i < s.length; ++i) {
            bytes32 k = s[i];
            uint256 j = i;
            while (j > 0 && s[j - 1] > k) {
                s[j] = s[j - 1];
                --j;
            }
            s[j] = k;
        }
    }

    function tree(bytes32[] memory sortedLeaves) internal pure returns (bytes32[] memory t) {
        uint256 n = sortedLeaves.length;
        t = new bytes32[](2 * n - 1);
        for (uint256 i = 0; i < n; ++i) {
            t[t.length - 1 - i] = sortedLeaves[i];
        }
        for (uint256 i = n - 1; i > 0; --i) {
            uint256 node = i - 1;
            t[node] = Hashes.commutativeKeccak256(t[2 * node + 1], t[2 * node + 2]);
        }
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        return tree(sortAsc(leaves))[0];
    }

    /// @param sortedIndex index of the leaf in ascending order
    function proof(bytes32[] memory t, uint256 sortedIndex) internal pure returns (bytes32[] memory p) {
        uint256 j = t.length - 1 - sortedIndex;
        uint256 depth;
        for (uint256 k = j; k > 0; k = (k - 1) / 2) {
            ++depth;
        }
        p = new bytes32[](depth);
        uint256 d;
        while (j > 0) {
            p[d++] = t[j % 2 == 1 ? j + 1 : j - 1];
            j = (j - 1) / 2;
        }
    }
}

/// @notice Days as the pool counts them: days since January 1, 1970, from a YYYYMMDD day.
library Days {
    function number(uint32 day) internal pure returns (uint256) {
        uint256 y = day / 10_000;
        uint256 m = (day / 100) % 100;
        uint256 d = day % 100;
        if (m <= 2) y -= 1;
        uint256 era = y / 400;
        uint256 yearOfEra = y - era * 400;
        uint256 dayOfYear = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468;
    }

    /// @return Midnight UTC at the start of the day.
    function start(uint32 day) internal pure returns (uint256) {
        return number(day) * 1 days;
    }
}

/// @notice Shared fixture: a test-dollar faucet, a mock seal with tenant "demo-vault", a factory, and a
///         synthetic book whose records change by day. A loan keeps its salt for life, as the publisher's do.
abstract contract ForgeV2Base is Test {
    bytes32 internal constant TENANT = keccak256("demo-vault");
    uint32 internal constant DAY0 = 20_260_801;
    uint32 internal constant DAY1 = 20_260_831;
    uint32 internal constant DAY2 = 20_260_930;
    uint32 internal constant DAY3 = 20_261_030;
    uint256 internal constant NOW = 1_793_491_200; // November 1, 2026: reports are signed and submitted from here

    uint256 internal constant POOL_LOANS = 6; // loans in the pool
    uint256 internal constant BOOK_EXTRA = 3; // other loans in the same book, not in the pool
    uint256 internal constant CAPACITY = 1_000_000e6; // the most the pool takes in deposits

    uint256 internal publisherPk = 0xA11CE;
    address internal publisher;
    address internal owner = makeAddr("owner");
    address internal guardian = makeAddr("guardian");
    address internal treasury = makeAddr("treasury");
    address internal originator = makeAddr("originator");
    address internal alice = makeAddr("alice"); // senior
    address internal bob = makeAddr("bob"); // mezzanine
    address internal carol = makeAddr("carol"); // equity
    address internal dave = makeAddr("dave"); // second senior

    TestDollar internal usd;
    MockPortfolioSeal internal seal;
    ForgeFactoryV2 internal factory;
    ForgeVaultV2 internal vault;

    uint16[3] internal alloc = [uint16(7500), uint16(1750), uint16(750)];
    uint32[3] internal apr = [uint32(600), uint32(1100), uint32(2000)];

    struct DayBook {
        bytes32[] tree;
        bytes32[] sortedLeaves;
        bytes32[] poolLeaves; // the pool's loans on this day, ascending
        ForgeVaultV2.LoanProof[] poolProofs; // matching order
    }

    mapping(uint32 day => DayBook) internal books;

    /// @dev The pool is created on DAY0, the day of its seal, and lends from then; reports wait for NOW, after the
    ///      last fixture day, so each one is about a period capital was out for.
    function setUp() public virtual {
        vm.warp(Days.start(DAY0));
        publisher = vm.addr(publisherPk);
        usd = new TestDollar();
        seal = new MockPortfolioSeal(owner);
        vm.prank(owner);
        seal.setTenant(TENANT, publisher, address(0));
        vm.prank(owner);
        factory = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 60);
        vm.prank(owner);
        factory.setSealApproved(address(seal), true);

        _sealDay(DAY0);
        _sealDay(DAY1);
        _sealDay(DAY2);
        _sealDay(DAY3);

        vault = _createPool(alloc, apr, 1 hours);
    }

    // --- Book fixtures ---

    function _salt(uint256 id, uint32) internal pure returns (bytes32) {
        return keccak256(abi.encode("salt", id));
    }

    function _recordHash(uint256 id, uint32 day) internal pure returns (bytes32) {
        return sha256(abi.encode("record", id, day));
    }

    function _leaf(bytes32 salt, bytes32 rh, uint32 day) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(TENANT, day, salt, rh))));
    }

    /// @dev Book on `day`: pool loans have ids 1..POOL_LOANS, other loans 101..; all leaves sealed together.
    function _sealDay(uint32 day) internal {
        uint256 total = POOL_LOANS + BOOK_EXTRA;
        bytes32[] memory leaves = new bytes32[](total);
        bytes32[] memory poolLeaves = new bytes32[](POOL_LOANS);
        for (uint256 i = 0; i < total; ++i) {
            uint256 id = i < POOL_LOANS ? i + 1 : 100 + i;
            leaves[i] = _leaf(_salt(id, day), _recordHash(id, day), day);
            if (i < POOL_LOANS) poolLeaves[i] = leaves[i];
        }
        DayBook storage b = books[day];
        b.sortedLeaves = MerkleTestLib.sortAsc(leaves);
        b.tree = MerkleTestLib.tree(b.sortedLeaves);
        bytes32[] memory poolSorted = MerkleTestLib.sortAsc(poolLeaves);
        delete b.poolProofs;
        delete b.poolLeaves;
        for (uint256 k = 0; k < poolSorted.length; ++k) {
            b.poolLeaves.push(poolSorted[k]);
            for (uint256 i = 0; i < POOL_LOANS; ++i) {
                uint256 id = i + 1;
                if (_leaf(_salt(id, day), _recordHash(id, day), day) != poolSorted[k]) continue;
                ForgeVaultV2.LoanProof storage lp = b.poolProofs.push();
                lp.salt = _salt(id, day);
                lp.recordHash = _recordHash(id, day);
                bytes32[] memory pr = MerkleTestLib.proof(b.tree, _indexOf(b.sortedLeaves, poolSorted[k]));
                for (uint256 m = 0; m < pr.length; ++m) {
                    lp.proof.push(pr[m]);
                }
            }
        }
        vm.prank(publisher);
        seal.publish(TENANT, day, b.tree[0], bytes32(0), bytes32(0), bytes32(0), uint32(total), 0);
    }

    function _indexOf(bytes32[] memory a, bytes32 x) internal pure returns (uint256) {
        for (uint256 i = 0; i < a.length; ++i) {
            if (a[i] == x) return i;
        }
        revert("not found");
    }

    function _proofs(uint32 day) internal view returns (ForgeVaultV2.LoanProof[] memory) {
        return books[day].poolProofs;
    }

    function _poolRoot(uint32 day) internal view returns (bytes32) {
        return MerkleTestLib.root(books[day].poolLeaves);
    }

    function _params(uint16[3] memory a, uint32[3] memory r, uint64 timelock)
        internal
        view
        returns (ForgeFactoryV2.CreatePoolParams memory)
    {
        return ForgeFactoryV2.CreatePoolParams({
            originator: originator,
            seal: address(seal),
            tenant: TENANT,
            sealDay: DAY0,
            poolLabel: "Demo pool",
            capacity: CAPACITY,
            allocationBps: a,
            aprBps: r,
            lossTimelock: timelock
        });
    }

    function _create(ForgeFactoryV2.CreatePoolParams memory p, ForgeVaultV2.LoanProof[] memory loans)
        internal
        returns (address)
    {
        vm.prank(owner);
        return factory.createPool(p, loans);
    }

    function _createPool(uint16[3] memory a, uint32[3] memory r, uint64 timelock) internal returns (ForgeVaultV2) {
        return ForgeVaultV2(_create(_params(a, r, timelock), _proofs(DAY0)));
    }

    /// @dev A loan backs one pool per factory, so a test that needs a second pool of these loans uses its own.
    function _poolFromAnotherFactory() internal returns (ForgeVaultV2) {
        vm.startPrank(owner);
        ForgeFactoryV2 f = new ForgeFactoryV2(address(usd), guardian, treasury, 0, 60);
        f.setSealApproved(address(seal), true);
        ForgeVaultV2 v = ForgeVaultV2(f.createPool(_params(alloc, apr, 1 hours), _proofs(DAY0)));
        vm.stopPrank();
        return v;
    }

    // --- Reports ---

    function _report(uint32 period, uint32 day, uint256 interest, uint256 defaulted, uint256 recovered)
        internal
        view
        returns (ForgeVaultV2.PerformanceReport memory)
    {
        return ForgeVaultV2.PerformanceReport({
            period: period,
            asOfDay: day,
            periodDays: 30,
            loanCount: uint32(POOL_LOANS),
            validUntil: uint64((block.timestamp > NOW ? block.timestamp : NOW) + 7 days),
            loansRoot: _poolRoot(day),
            scheduled: interest + 100e6,
            interest: interest,
            principal: 0,
            delinquent: 0,
            defaulted: defaulted,
            recovered: recovered
        });
    }

    /// @dev Signing moves the clock to NOW if it is earlier, so the report's day has passed.
    function _sign(ForgeVaultV2 v, ForgeVaultV2.PerformanceReport memory r, uint256 pk)
        internal
        returns (bytes memory)
    {
        if (block.timestamp < NOW) vm.warp(NOW);
        bytes32 digest = v.reportDigest(r);
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(pk, digest);
        return abi.encodePacked(rr, ss, vv);
    }

    function _submit(ForgeVaultV2 v, ForgeVaultV2.PerformanceReport memory r) internal {
        bytes memory sig = _sign(v, r, publisherPk);
        ForgeVaultV2.LoanProof[] memory proofs = _proofs(r.asOfDay);
        vm.prank(originator);
        v.submitReport(r, proofs, sig);
    }

    // --- Money helpers ---

    function _fund(address who, uint256 amount) internal {
        deal(address(usd), who, usd.balanceOf(who) + amount);
        vm.prank(who);
        usd.approve(address(vault), type(uint256).max);
    }

    function _deposit(address who, uint8 tranche, uint256 amount) internal returns (uint256) {
        _fund(who, amount);
        vm.prank(who);
        return vault.deposit(tranche, amount);
    }

    /// @dev Standard book: 75,000 / 17,500 / 7,500 test dollars, fully drawn.
    function _fundAndDraw() internal {
        _deposit(alice, 0, 75_000e6);
        _deposit(bob, 1, 17_500e6);
        _deposit(carol, 2, 7_500e6);
        vm.prank(originator);
        vault.drawdown(100_000e6);
        _fund(originator, 10_000_000e6);
    }
}
