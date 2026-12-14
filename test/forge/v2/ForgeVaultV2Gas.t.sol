// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {Vm} from "@forge-std/Vm.sol";
import {console2} from "@forge-std/console2.sol";
import {VmSafe} from "@forge-std/Vm.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {MerkleTestLib, Days} from "./ForgeV2Base.sol";
import {MockStablecoin} from "./MockStablecoin.sol";
import {ForgeVaultV2} from "../../../src/forge/ForgeVaultV2.sol";
import {ForgeFactoryV2} from "../../../src/forge/ForgeFactoryV2.sol";
import {PortfolioSeal} from "../../../src/attest/PortfolioSeal.sol";

/// @notice The pool against the real PortfolioSeal at MAX_LOANS, in a book of about 92,000 loans. `forge test` leaves
///         the EVM's size limits off, so this measures every contract created against them, and it also runs with them
///         on: FOUNDRY_CODE_SIZE_LIMIT=24576. Contracts come from their artifacts, because `new` would put their
///         creation code in this contract's own, and it would not fit.
contract ForgeVaultV2Gas is Test {
    bytes32 constant TENANT = keccak256("lender");
    uint32 constant DAY0 = 20_270_101;
    uint32 constant DAY1 = 20_270_131;
    uint256 constant BLOCK_GAS_LIMIT = 15_000_000; // C-Chain's target; a private L1 sets its own
    uint256 constant CODE_LIMIT = 24_576; // EIP-170
    uint256 constant INITCODE_LIMIT = 49_152; // EIP-3860
    uint256 constant TX_SIZE_LIMIT = 128 * 1024; // a node's mempool refuses a larger transaction (txMaxSize)
    uint256 constant TX_ENVELOPE = 256; // what a signed transaction adds around its calldata, at most
    uint256 publisherPk = 0xA11CE;
    PortfolioSeal seal;
    MockStablecoin usd;
    ForgeFactoryV2 factory;

    function setUp() public {
        vm.warp(1_893_456_000); // January 1, 2030
        seal = PortfolioSeal(deployCode("PortfolioSeal.sol:PortfolioSeal", abi.encode(address(this))));
        seal.setTenant(TENANT, vm.addr(publisherPk), address(0));
        usd = MockStablecoin(deployCode("MockStablecoin.sol:MockStablecoin"));
        factory = ForgeFactoryV2(
            deployCode(
                "ForgeFactoryV2.sol:ForgeFactoryV2",
                abi.encode(address(usd), makeAddr("guardian"), makeAddr("treasury"), uint16(0), uint64(60))
            )
        );
        factory.setSealApproved(address(seal), true);
    }

    function _book(uint32 day, uint256 n, uint256 extraDepth)
        internal
        view
        returns (ForgeVaultV2.LoanProof[] memory proofs, bytes32 poolRoot, bytes32 bookRoot)
    {
        bytes32[] memory leaves = new bytes32[](n);
        bytes32[] memory recs = new bytes32[](n);
        for (uint256 i = 0; i < n; ++i) {
            recs[i] = keccak256(abi.encode("r", day, i));
            leaves[i] = seal.leaf(TENANT, day, keccak256(abi.encode("s", i)), recs[i]);
        }
        bytes32[] memory sorted = MerkleTestLib.sortAsc(leaves);
        bytes32[] memory t = MerkleTestLib.tree(sorted);
        poolRoot = t[0];
        bytes32[] memory top = new bytes32[](extraDepth);
        bookRoot = t[0];
        for (uint256 d = 0; d < extraDepth; ++d) {
            top[d] = keccak256(abi.encode("sibling", day, d));
            bookRoot = Hashes.commutativeKeccak256(bookRoot, top[d]);
        }
        proofs = new ForgeVaultV2.LoanProof[](n);
        for (uint256 k = 0; k < n; ++k) {
            uint256 idx;
            for (uint256 i = 0; i < n; ++i) {
                if (leaves[i] == sorted[k]) {
                    idx = i;
                    break;
                }
            }
            bytes32[] memory lower = MerkleTestLib.proof(t, k);
            bytes32[] memory full = new bytes32[](lower.length + extraDepth);
            for (uint256 m = 0; m < lower.length; ++m) {
                full[m] = lower[m];
            }
            for (uint256 m = 0; m < extraDepth; ++m) {
                full[lower.length + m] = top[m];
            }
            proofs[k] = ForgeVaultV2.LoanProof({salt: keccak256(abi.encode("s", idx)), recordHash: recs[idx], proof: full});
        }
    }

    function _params() internal returns (ForgeFactoryV2.CreatePoolParams memory) {
        return ForgeFactoryV2.CreatePoolParams({
            originator: makeAddr("originator"),
            seal: address(seal),
            tenant: TENANT,
            sealDay: DAY0,
            poolLabel: "pool",
            capacity: 1_000_000e6,
            allocationBps: [uint16(7500), uint16(1750), uint16(750)],
            aprBps: [uint32(600), uint32(1100), uint32(2000)],
            lossTimelock: 1 hours
        });
    }

    function _calldataGas(bytes memory data) internal pure returns (uint256 g) {
        for (uint256 i = 0; i < data.length; ++i) {
            g += data[i] == 0 ? 4 : 16;
        }
    }

    function _assertCreatesFit(Vm.AccountAccess[] memory accesses) internal pure returns (uint256 created) {
        for (uint256 i = 0; i < accesses.length; ++i) {
            if (accesses[i].kind != VmSafe.AccountAccessKind.Create) continue;
            ++created;
            assertLe(accesses[i].data.length, INITCODE_LIMIT, "initcode over EIP-3860");
            assertLe(accesses[i].deployedCode.length, CODE_LIMIT, "runtime over EIP-170");
        }
    }

    function test_creatingTheFactoryAndAPoolAtMaxLoansFitsTheSizeLimits() public {
        vm.startStateDiffRecording();
        address f = deployCode(
            "ForgeFactoryV2.sol:ForgeFactoryV2",
            abi.encode(address(usd), makeAddr("guardian"), makeAddr("treasury"), uint16(0), uint64(60))
        );
        assertEq(_assertCreatesFit(vm.stopAndReturnStateDiff()), 2, "the factory and its deployer");
        assertTrue(f != address(0));

        (ForgeVaultV2.LoanProof[] memory p0,, bytes32 book0) = _book(DAY0, 180, 9);
        vm.prank(vm.addr(publisherPk));
        seal.publish(TENANT, DAY0, book0, bytes32(0), keccak256("f"), keccak256("c"), 92_160, 0);
        ForgeFactoryV2.CreatePoolParams memory params = _params();
        vm.startStateDiffRecording();
        ForgeVaultV2 v = ForgeVaultV2(factory.createPool(params, p0));
        assertEq(_assertCreatesFit(vm.stopAndReturnStateDiff()), 1, "the pool");
        assertEq(v.loanCount(), 180);
    }

    /// forge-config: default.isolate = true
    function test_createAndReportFitABlockAndATransactionAtMaxLoans() public {
        vm.warp(Days.start(DAY0)); // the pool lends on its seal day
        uint256 n = 180;
        (ForgeVaultV2.LoanProof[] memory p0,, bytes32 book0) = _book(DAY0, n, 9);
        vm.prank(vm.addr(publisherPk));
        seal.publish(TENANT, DAY0, book0, bytes32(0), keccak256("f"), keccak256("c"), 92_160, 0);
        ForgeFactoryV2.CreatePoolParams memory params = _params();
        ForgeVaultV2 v = ForgeVaultV2(factory.createPool(params, p0));
        bytes memory createData = abi.encodeCall(factory.createPool, (params, p0));
        uint256 create = vm.lastCallGas().gasTotalUsed + _calldataGas(createData) + 21_000;

        address inv = makeAddr("inv");
        usd.mint(inv, 100_000e6);
        vm.startPrank(inv);
        usd.approve(address(v), type(uint256).max);
        v.deposit(0, 75_000e6);
        v.deposit(1, 17_500e6);
        v.deposit(2, 7_500e6);
        vm.stopPrank();
        vm.prank(makeAddr("originator"));
        v.drawdown(100_000e6);
        vm.warp(1_893_456_000); // and reports from 2030

        (ForgeVaultV2.LoanProof[] memory p1, bytes32 root1, bytes32 book1) = _book(DAY1, n, 9);
        vm.prank(vm.addr(publisherPk));
        seal.publish(TENANT, DAY1, book1, bytes32(0), keccak256("f"), keccak256("c"), 92_160, 0);
        ForgeVaultV2.PerformanceReport memory r;
        r.period = 1;
        r.asOfDay = DAY1;
        r.periodDays = 30;
        r.loanCount = uint32(n);
        r.validUntil = uint64(block.timestamp);
        r.loansRoot = root1;
        (uint8 vv, bytes32 rr, bytes32 ss) = vm.sign(publisherPk, v.reportDigest(r));
        bytes memory sig = abi.encodePacked(rr, ss, vv);
        v.submitReport(r, p1, sig);
        bytes memory reportData = abi.encodeCall(v.submitReport, (r, p1, sig));
        uint256 report = vm.lastCallGas().gasTotalUsed + _calldataGas(reportData) + 21_000;

        console2.log("createPool gas", create);
        console2.log("submitReport gas", report);
        console2.log("createPool calldata bytes", createData.length);
        console2.log("submitReport calldata bytes", reportData.length);
        assertLt(create, BLOCK_GAS_LIMIT);
        assertLt(report, BLOCK_GAS_LIMIT);
        assertLt(createData.length + TX_ENVELOPE, TX_SIZE_LIMIT);
        assertLt(reportData.length + TX_ENVELOPE, TX_SIZE_LIMIT);
    }
}
