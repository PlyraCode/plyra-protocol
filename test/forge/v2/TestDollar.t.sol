// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "@forge-std/Test.sol";
import {TestDollar} from "../../../src/forge/TestDollar.sol";

contract TestDollarTest is Test {
    TestDollar usd;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_790_000_000);
        usd = new TestDollar();
    }

    function test_metadata() public view {
        assertEq(usd.decimals(), 6);
        assertEq(usd.symbol(), "tUSD");
        assertEq(usd.name(), "Plyra Test Dollar");
        assertEq(usd.totalSupply(), 0);
    }

    function test_claim_mintsToCaller_onceACooldown() public {
        vm.prank(alice);
        usd.claim();
        assertEq(usd.balanceOf(alice), usd.CLAIM_AMOUNT());
        uint256 next = usd.nextClaimAt(alice);
        assertEq(next, block.timestamp + 1 days);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TestDollar.ClaimTooSoon.selector, next));
        usd.claim();

        vm.warp(next);
        vm.prank(alice);
        usd.claim();
        assertEq(usd.balanceOf(alice), 2 * usd.CLAIM_AMOUNT());
    }

    function test_claim_globalDailyCap() public {
        uint256 perDay = usd.DAILY_CAP() / usd.CLAIM_AMOUNT();
        vm.warp((block.timestamp / 1 days) * 1 days); // start of a UTC day
        for (uint256 i = 0; i < perDay; ++i) {
            vm.prank(address(uint160(0x1000 + i)));
            usd.claim();
        }
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TestDollar.DailyCapReached.selector, block.timestamp / 1 days));
        usd.claim();
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        usd.claim();
        assertEq(usd.balanceOf(bob), usd.CLAIM_AMOUNT());
    }

    function test_noPrivilegedMintOrBurnFrom() public {
        vm.prank(alice);
        usd.claim();
        (bool okMint,) = address(usd).call(abi.encodeWithSignature("mint(address,uint256)", bob, 1e6));
        assertFalse(okMint, "no mint");
        (bool okBurn,) = address(usd).call(abi.encodeWithSignature("burn(address,uint256)", alice, 1e6));
        assertFalse(okBurn, "no burn(from)");
        (bool okGen,) = address(usd).call(abi.encodeWithSignature("generateYield(address,uint256)", bob, 1e6));
        assertFalse(okGen, "no yield minting");
        assertEq(usd.balanceOf(alice), usd.CLAIM_AMOUNT());
        assertEq(usd.balanceOf(bob), 0);
    }

    function testFuzz_supplyOnlyFromClaims(uint8 claimers) public {
        uint256 n = bound(claimers, 1, 50);
        for (uint256 i = 0; i < n; ++i) {
            vm.prank(address(uint160(0x5000 + i)));
            usd.claim();
        }
        assertEq(usd.totalSupply(), n * usd.CLAIM_AMOUNT());
    }
}
