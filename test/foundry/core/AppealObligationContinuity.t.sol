// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import "forge-std/Test.sol";
import "./AppealWindowEnforcement.t.sol";
import "../../../contracts/shared/BondLedger.sol";
import "../../../contracts/modules/decentralized-resolution-module/incentive/ResolverIncentiveModuleV2BondLedger.sol";
import "../../../packages/sew-core/contracts/modules/decentralized-resolution-module/DecentralizedResolverStructs.sol";

/// @dev Regressions for workflow-bound appeal-bond authority and zero-cost appeals.
contract AppealObligationContinuityTest is AppealWindowEnforcementTest {
    function _deployBondLedgerFacade()
        internal
        returns (BondLedger ledger, ResolverIncentiveModuleV2BondLedger facade)
    {
        ledger = new BondLedger(address(this));
        facade = new ResolverIncentiveModuleV2BondLedger(address(this), address(paymentLib), address(ledger));
        facade.grantRole(facade.ROLE_TIMELOCK(), address(this));
        facade.registerEscrowContract(address(escrow));
        facade.registerEscrowContract(address(resolutionModule));
        facade.setResolutionModule(address(resolutionModule));
        ledger.addAuthorizedCaller(address(facade));
    }

    function _configureAppealCost(bool enabled) internal {
        DecentralizedResolverStructs.EscalationCostConfig memory costConfig =
            DecentralizedResolverStructs.EscalationCostConfig({
                enabled: enabled,
                curveType: DecentralizedResolverStructs.CostCurveType.QUADRATIC,
                baseCost: enabled ? 0.01 ether : 0,
                stepSize: 0.01 ether,
                multiplier: 0,
                bondToken: address(0)
            });
        vm.prank(timelock);
        resolutionModule.queueEscalationCostConfig(costConfig);
        vm.warp(block.timestamp + 7 days + 1);
        vm.prank(timelock);
        resolutionModule.activateEscalationCostConfig();
    }

    function _decideRound(uint256 workflowId) internal returns (address resolver) {
        (resolver,) = resolutionModule.getDisputeResolver(workflowId, address(escrow), "");
        vm.prank(resolver);
        escrow.releaseAsDisputeResolver(workflowId, bytes32("obligation-continuity"));
    }

    function test_creationSnapshotKeepsBondDispositionOnOriginalIncentiveModule() public {
        _configureAppealCost(true);
        (BondLedger ledger, ResolverIncentiveModuleV2BondLedger snapshottedModule) = _deployBondLedgerFacade();

        vm.prank(timelock);
        resolutionModule.setIncentiveModule(address(snapshottedModule));
        uint256 workflowId = createEscrow();

        // No dispute exists yet, so the current guard permits rotation. The escrow
        // must still complete all incentive operations through its creation snapshot.
        vm.prank(timelock);
        resolutionModule.setIncentiveModule(address(incentiveModule));

        raiseDispute(workflowId);
        _decideRound(workflowId);

        (uint256 bondAmount,) = resolutionModule.getRequiredAppealBond(
            workflowId, address(escrow), 0, abi.encode(address(token), buyer, seller, ESCROW_AMOUNT, address(0))
        );
        vm.prank(buyer);
        token.approve(address(escrow), bondAmount);
        vm.prank(buyer);
        escrow.escalateDispute(workflowId);

        // No governance transition may sever an obligation opened under this
        // workflow's module and BondLedger operator. Exercise the linked guards
        // together, then prove the same appeal can still reach settlement.
        vm.expectRevert();
        vm.prank(timelock);
        resolutionModule.setIncentiveModule(address(0xCAFE));
        vm.expectRevert();
        snapshottedModule.setResolutionModule(address(incentiveModule));
        vm.expectRevert();
        vm.prank(timelock);
        resolutionModule.unregisterEscrowContract(address(escrow));
        vm.expectRevert();
        snapshottedModule.unregisterEscrowContract(address(escrow));
        vm.expectRevert(
            abi.encodeWithSelector(
                BondLedger.AuthorizedCallerHasPendingBonds.selector, address(snapshottedModule), uint256(1)
            )
        );
        ledger.removeAuthorizedCaller(address(snapshottedModule));

        assertEq(address(resolutionModule.incentiveModule()), address(incentiveModule));
        assertEq(snapshottedModule.resolutionModule(), address(resolutionModule));
        assertEq(ledger.pendingBondsByOperator(address(snapshottedModule)), 1);

        // The higher-round decision must settle the bond in the same module that
        // recorded it, even though governance rotated the global default.
        _decideRound(workflowId);
        assertEq(ledger.pendingBondsByOperator(address(snapshottedModule)), 0);
        assertEq(snapshottedModule.totalBondsPaidToResolvers(), bondAmount);
    }

    function test_zeroCostAppealDoesNotAttemptToSettleMissingBond() public {
        _configureAppealCost(false);
        (, ResolverIncentiveModuleV2BondLedger facade) = _deployBondLedgerFacade();
        vm.prank(timelock);
        resolutionModule.setIncentiveModule(address(facade));

        uint256 workflowId = createEscrow();
        raiseDispute(workflowId);
        _decideRound(workflowId);

        (uint256 bondAmount,) = resolutionModule.getRequiredAppealBond(
            workflowId, address(escrow), 0, abi.encode(address(token), buyer, seller, ESCROW_AMOUNT, address(0))
        );
        assertEq(bondAmount, 0);
        vm.prank(buyer);
        escrow.escalateDispute(workflowId);

        // This ruling is valid despite no bond position having been opened.
        _decideRound(workflowId);
    }
}
