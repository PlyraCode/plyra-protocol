// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Script, console} from "forge-std/Script.sol";
import {PortfolioSeal} from "../src/attest/PortfolioSeal.sol";
import {ForgeFactoryV2} from "../src/forge/ForgeFactoryV2.sol";
import {TestDollar} from "../src/forge/TestDollar.sol";

/// @title DeployLocal
/// @notice Deploys PortfolioSeal and ForgeFactoryV2 on a local chain with the production settings, so the
///         in-scope contracts can be tested as they will run.
/// @dev    Production settings, as the production deploy uses them:
///           - The factory's asset is a 6-decimal USD stablecoin. Locally that is TestDollar (6 decimals).
///           - The protocol fee is 0 bps.
///           - The minimum loss timelock is one day.
///           - The guardian (loss veto) and the treasury are the owner.
///           - The owner of the seal and of the factory is a multisig. Locally the OWNER key stands in for it.
///           - The factory approves the seal on its own chain, then is handed to the owner, who accepts it
///             (two-step transfer). The deployer keeps no role.
///
///         Run against anvil (the keys default to anvil's first two accounts):
///           anvil
///           forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
///         Optional: DEPLOYER_PRIVATE_KEY, OWNER_PRIVATE_KEY.
contract DeployLocal is Script {
    uint256 public constant ANVIL_CHAIN_ID = 31_337;
    uint16 public constant PROTOCOL_FEE_BPS = 0;
    uint64 public constant MIN_LOSS_TIMELOCK = 1 days;

    // anvil's well-known development accounts 0 and 1. They hold nothing anywhere else.
    uint256 internal constant ANVIL_KEY_0 = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 internal constant ANVIL_KEY_1 = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;

    struct Deployed {
        TestDollar asset;
        PortfolioSeal seal;
        ForgeFactoryV2 factory;
        address owner;
    }

    function run() external returns (Deployed memory d) {
        d = deploy(vm.envOr("DEPLOYER_PRIVATE_KEY", ANVIL_KEY_0), vm.envOr("OWNER_PRIVATE_KEY", ANVIL_KEY_1));

        console.log("TestDollar", address(d.asset));
        console.log("PortfolioSeal", address(d.seal));
        console.log("ForgeFactoryV2", address(d.factory));
        console.log("ForgeVaultV2Deployer", address(d.factory.deployer()));
        console.log("owner, guardian and treasury", d.owner);
    }

    function deploy(uint256 deployerKey, uint256 ownerKey) public returns (Deployed memory d) {
        require(block.chainid == ANVIL_CHAIN_ID, "DeployLocal: local chain only");
        d.owner = vm.addr(ownerKey);
        require(d.owner != vm.addr(deployerKey), "DeployLocal: the owner must not be the deployer");

        vm.startBroadcast(deployerKey);
        d.asset = new TestDollar();
        d.seal = new PortfolioSeal(d.owner);
        d.factory = new ForgeFactoryV2(address(d.asset), d.owner, d.owner, PROTOCOL_FEE_BPS, MIN_LOSS_TIMELOCK);
        d.factory.setSealApproved(address(d.seal), true);
        d.factory.transferOwnership(d.owner);
        vm.stopBroadcast();

        vm.startBroadcast(ownerKey);
        d.factory.acceptOwnership();
        vm.stopBroadcast();

        require(d.seal.owner() == d.owner, "DeployLocal: seal owner");
        require(d.factory.owner() == d.owner, "DeployLocal: factory owner");
        require(d.factory.approvedSeal(address(d.seal)), "DeployLocal: seal not approved");
        require(d.factory.asset() == address(d.asset), "DeployLocal: asset");
        require(d.factory.protocolFeeBps() == PROTOCOL_FEE_BPS, "DeployLocal: fee");
    }
}
