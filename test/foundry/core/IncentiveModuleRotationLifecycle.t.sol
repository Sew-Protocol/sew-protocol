// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import "./AppealWindowEnforcement.t.sol";

contract IncentiveModuleRotationLifecycleTest is AppealWindowEnforcementTest {
    function test_cannotUnregisterEscrowWithActiveObligationsAndCanAfterClose() public {
        uint256 workflowId = createEscrow();
        raiseDispute(workflowId);

        assertEq(resolutionModule.activeDisputeCountByEscrow(address(escrow)), 1);

        address unrelatedEscrow = makeAddr("unrelated-escrow");
        vm.prank(timelock);
        resolutionModule.registerEscrowContract(unrelatedEscrow);
        vm.prank(timelock);
        incentiveModule.registerEscrowContract(unrelatedEscrow);
        vm.prank(timelock);
        resolutionModule.unregisterEscrowContract(unrelatedEscrow);
        vm.prank(timelock);
        incentiveModule.unregisterEscrowContract(unrelatedEscrow);
        assertFalse(resolutionModule.registeredEscrowContracts(unrelatedEscrow));
        assertFalse(incentiveModule.registeredEscrowContracts(unrelatedEscrow));

        vm.expectRevert(
            abi.encodeWithSignature("EscrowHasActiveDisputes(address,uint256)", address(escrow), 1)
        );
        vm.prank(timelock);
        resolutionModule.unregisterEscrowContract(address(escrow));
        assertTrue(resolutionModule.registeredEscrowContracts(address(escrow)));

        vm.expectRevert(
            abi.encodeWithSignature("EscrowHasActiveDisputes(address,uint256)", address(escrow), 1)
        );
        vm.prank(timelock);
        incentiveModule.unregisterEscrowContract(address(escrow));
        assertTrue(incentiveModule.registeredEscrowContracts(address(escrow)));

        (address resolver,) = resolutionModule.getDisputeResolver(workflowId, address(escrow), "");
        vm.prank(resolver);
        escrow.releaseAsDisputeResolver(workflowId, bytes32("unregister-after-close"));
        vm.warp(block.timestamp + 2 days);
        escrow.executePendingSettlement(workflowId);
        assertEq(resolutionModule.activeDisputeCountByEscrow(address(escrow)), 0);

        vm.prank(timelock);
        resolutionModule.unregisterEscrowContract(address(escrow));
        vm.prank(timelock);
        incentiveModule.unregisterEscrowContract(address(escrow));
        assertFalse(resolutionModule.registeredEscrowContracts(address(escrow)));
        assertFalse(incentiveModule.registeredEscrowContracts(address(escrow)));
    }

    function test_incentiveModuleCannotRotateResolutionModuleWithActiveDispute() public {
        uint256 workflowId = createEscrow();
        raiseDispute(workflowId);

        vm.expectRevert();
        vm.prank(timelock);
        incentiveModule.setResolutionModule(address(0xCAFE));

        assertEq(incentiveModule.resolutionModule(), address(resolutionModule));
    }

    function test_incentiveModuleMayRotateResolutionModuleAfterDisputesClose() public {
        uint256 workflowId = createEscrow();
        raiseDispute(workflowId);
        (address resolver,) = resolutionModule.getDisputeResolver(workflowId, address(escrow), "");
        vm.prank(resolver);
        escrow.releaseAsDisputeResolver(workflowId, bytes32("rotation-lifecycle"));

        vm.warp(block.timestamp + 2 days);
        escrow.executePendingSettlement(workflowId);

        vm.prank(timelock);
        incentiveModule.setResolutionModule(address(0xCAFE));
        assertEq(incentiveModule.resolutionModule(), address(0xCAFE));
    }
}
