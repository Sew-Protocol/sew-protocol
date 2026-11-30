// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import "./AppealWindowEnforcement.t.sol";

contract IncentiveModuleRotationLifecycleTest is AppealWindowEnforcementTest {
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
