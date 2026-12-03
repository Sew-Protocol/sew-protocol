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

    function _deployAndRegisterSecondEscrow(
        ResolverIncentiveModuleV2BondLedger facade
    ) internal returns (EscrowVault secondEscrow) {
        secondEscrow = new EscrowVault(ESCROW_FEE, feeAddress, address(moduleManagement));
        secondEscrow.grantRole(secondEscrow.ROLE_ADMIN_CONTRACT(), address(this));
        secondEscrow.grantRole(secondEscrow.ROLE_ADMIN_CONTRACT(), address(adminContract));
        secondEscrow.grantRole(secondEscrow.ROLE_TIMELOCK(), address(this));
        secondEscrow.grantRole(secondEscrow.ROLE_TIMELOCK(), timelock);
        secondEscrow.setCreationPolicy(address(creationPolicy));
        secondEscrow.setBondCollector(address(bondCollector));

        moduleManagement.registerEscrowContract(address(secondEscrow));
        bondCollector.registerEscrowContract(address(secondEscrow));
        resolutionModule.registerEscrowContract(address(secondEscrow));
        facade.registerEscrowContract(address(secondEscrow));

        adminContract.queueResolutionModule(address(secondEscrow), address(resolutionModule));
        vm.warp(block.timestamp + 7 days + 1);
        adminContract.activateResolutionModule(address(secondEscrow));
    }

    function _createEscrowOn(EscrowVault target) internal returns (uint256 workflowId) {
        vm.startPrank(buyer);
        token.approve(address(target), ESCROW_AMOUNT);
        workflowId = target.createEscrow(
            address(token),
            seller,
            ESCROW_AMOUNT,
            EscrowSettings({
                customResolver: address(0),
                releaseAddress: address(0),
                yieldPreset: YieldPreset.OFF,
                autoReleaseTime: 0,
                autoCancelTime: 0
            })
        );
        vm.stopPrank();
    }

    function _raiseDisputeOn(EscrowVault target, uint256 workflowId) internal {
        vm.prank(address(target));
        resolutionModule.setEscrowCategory(workflowId, address(target), keccak256("TEST_CATEGORY"));
        vm.prank(buyer);
        target.raiseDispute(workflowId);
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

    function test_twoRegisteredEscrowsCannotMutateEachOthersSharedDrmAndBondLedgerState() public {
        _configureAppealCost(true);
        (BondLedger ledger, ResolverIncentiveModuleV2BondLedger facade) = _deployBondLedgerFacade();
        vm.prank(timelock);
        resolutionModule.setIncentiveModule(address(facade));

        EscrowVault secondEscrow = _deployAndRegisterSecondEscrow(facade);
        uint256 escrowAWorkflow = createEscrow();
        uint256 escrowBWorkflow = _createEscrowOn(secondEscrow);
        assertEq(escrowAWorkflow, escrowBWorkflow, "workflow ids should overlap across vaults");

        _raiseDisputeOn(escrow, escrowAWorkflow);
        _raiseDisputeOn(secondEscrow, escrowBWorkflow);

        (address resolverB,) = resolutionModule.getDisputeResolver(
            escrowBWorkflow, address(secondEscrow), ""
        );
        bytes memory escrowDataB = abi.encode(address(token), buyer, seller, ESCROW_AMOUNT, address(0));

        // A registered escrow cannot spoof B when changing B's category, appeal
        // round, or resolver decision. Each revert must leave B's workflow intact.
        vm.expectRevert();
        vm.prank(address(escrow));
        resolutionModule.setEscrowCategory(escrowBWorkflow, address(secondEscrow), keccak256("SPOOFED"));

        vm.expectRevert();
        vm.prank(address(escrow));
        resolutionModule.executeEscalation(escrowBWorkflow, address(secondEscrow), escrowDataB);

        vm.expectRevert();
        vm.prank(address(escrow));
        resolutionModule.recordResolution(
            escrowBWorkflow,
            address(secondEscrow),
            resolverB,
            ResolutionOutcome.RELEASE,
            1
        );

        vm.expectRevert();
        vm.prank(address(escrow));
        resolutionModule.finalizeDispute(escrowBWorkflow, address(secondEscrow));

        assertEq(resolutionModule.escrowCategory(address(secondEscrow), escrowBWorkflow), keccak256("TEST_CATEGORY"));
        (address resolverBAfter,) = resolutionModule.getDisputeResolver(
            escrowBWorkflow, address(secondEscrow), ""
        );
        assertEq(resolverBAfter, resolverB);

        // B can still decide and post its own appeal bond. A cannot use the
        // shared incentive adapter to create a bond position attributed to B.
        vm.prank(resolverB);
        secondEscrow.releaseAsDisputeResolver(escrowBWorkflow, bytes32("round-zero"));
        uint256 bondAmount;
        (bondAmount,) = resolutionModule.getRequiredAppealBond(
            escrowBWorkflow,
            address(secondEscrow),
            0,
            escrowDataB
        );
        vm.prank(buyer);
        token.approve(address(secondEscrow), bondAmount);
        vm.prank(buyer);
        secondEscrow.escalateDispute(escrowBWorkflow);

        uint8 bondRound = 1;
        bytes32 bondIdB = keccak256(abi.encode(address(secondEscrow), escrowBWorkflow, bondRound));
        assertTrue(ledger.hasBond(bondIdB));
        assertEq(ledger.pendingBondsByOperator(address(facade)), 1);

        vm.expectRevert();
        vm.prank(address(escrow));
        facade.forfeitAppealBondLedger(escrowBWorkflow, address(secondEscrow), bondRound, "spoofed disposition");

        vm.expectRevert();
        vm.prank(address(escrow));
        facade.recordAppealBond(
            escrowBWorkflow,
            address(secondEscrow),
            buyer,
            buyer,
            bondAmount,
            address(token),
            bondRound
        );

        assertEq(ledger.pendingBondsByOperator(address(facade)), 1);
        assertEq(ledger.getBond(bondIdB).principal, bondAmount);
        (, uint8 currentRound,) = resolutionModule.getAppealDeadlineAndRound(
            escrowBWorkflow, address(secondEscrow)
        );
        assertEq(currentRound, 1);
    }
}
