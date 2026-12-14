// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Test} from "forge-std/Test.sol";
import {DeployLocal} from "../../script/DeployLocal.s.sol";

contract DeployLocalTest is Test {
    DeployLocal internal script;

    function setUp() public {
        script = new DeployLocal();
    }

    function test_DeploysWithTheProductionSettings() public {
        DeployLocal.Deployed memory d = script.run();

        assertEq(d.asset.decimals(), 6);
        assertEq(d.seal.owner(), d.owner);
        assertEq(d.factory.owner(), d.owner);
        assertEq(d.factory.pendingOwner(), address(0));
        assertEq(d.factory.guardian(), d.owner);
        assertEq(d.factory.treasury(), d.owner);
        assertEq(d.factory.protocolFeeBps(), 0);
        assertEq(d.factory.minLossTimelock(), 1 days);
        assertEq(d.factory.asset(), address(d.asset));
        assertTrue(d.factory.approvedSeal(address(d.seal)));
    }

    function test_RefusesAnyChainButTheLocalOne() public {
        vm.chainId(43_114);
        vm.expectRevert(bytes("DeployLocal: local chain only"));
        script.run();
    }

    function test_RefusesAnOwnerThatIsTheDeployer() public {
        vm.expectRevert(bytes("DeployLocal: the owner must not be the deployer"));
        script.deploy(1, 1);
    }
}
