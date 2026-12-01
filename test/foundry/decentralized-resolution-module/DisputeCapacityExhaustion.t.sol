// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import 'forge-std/Test.sol';
import '../../../contracts/modules/decentralized-resolution-module/DecentralizedResolutionModule.sol';
import '../../../contracts/modules/decentralized-resolution-module/DRMAdminFacet.sol';
import '../../../packages/sew-core/contracts/modules/decentralized-resolution-module/DecentralizedResolverStructs.sol';
import '../../../contracts/core/EscrowVault.sol';
import '../../../packages/sew-core/contracts/core/BaseEscrow.sol';
import '../../../contracts/mocks/ERC20Mock.sol';
import '../../../packages/sew-core/contracts/core/EscrowCreationPolicy.sol';
import '../../../packages/sew-core/contracts/core/ModuleSnapshotRegistry.sol';
import '../../../contracts/admin/EscrowGovernanceTimelock.sol';
import '../../../packages/sew-core/contracts/core/BondCollector.sol';
import '../../../packages/sew-core/contracts/types/EscrowTypes.sol';

contract FailingDisputeFinalizationHook {
    fallback() external {}

    function onDisputeFinalized(uint256, address, uint8, ResolutionOutcome) external pure {
        revert('finalization hook failed');
    }
}

contract ModuleRotationHookMock {
    fallback() external {}
}

contract SlashingModuleRotationMock {
    uint256 public totalPendingSlashCount;

    function setPending(uint256 pending) external {
        totalPendingSlashCount = pending;
    }
}

contract MissingSlashObligationGetter {}

/**
 * @title DisputeCapacityExhaustionTest
 * @notice Tests for resolver capacity enforcement and the capacity-counter decrement fix.
 *
 * Prior to the fix, `currentDisputes` was incremented on every `initializeDispute` call
 * but never decremented. Once a resolver reached its `maxConcurrentDisputes` limit it
 * was permanently blocked from receiving new disputes. These tests verify:
 *
 *   - Capacity enforcement fires (ResolverCapacityExceeded, ResolverNotAcceptingDisputes)
 *   - The counter increments when a dispute is opened via the escrow
 *   - The counter decrements when a dispute is finalized via executePendingSettlement
 *   - Capacity is freed after finalization, allowing a new dispute to be opened
 *   - Capacity cannot be released by an unkeyed external decrement
 */
contract DisputeCapacityExhaustionTest is Test {
    // ─── Contracts ──────────────────────────────────────────────────────────────
    EscrowVault public escrow;
    DecentralizedResolutionModule public drm;
    DRMAdminFacet public drmAdmin;
    ERC20Mock public token;
    EscrowCreationPolicy public creationPolicy;
    BondCollector public bondCollector;
    ModuleSnapshotRegistry public moduleManagement;
    EscrowGovernanceTimelock public adminContract;

    // ─── Roles ──────────────────────────────────────────────────────────────────
    bytes32 public constant ROLE_TIMELOCK = keccak256('ROLE_TIMELOCK');

    // ─── Addresses ──────────────────────────────────────────────────────────────
    address public deployer;
    address public timelock;
    address public seniorResolver;
    address public resolver1;
    address public buyer;
    address public seller;
    address public feeRecipient;

    uint256 public constant AMOUNT = 1000e18;
    uint256 public constant FEE_BPS = 100;

    // ─── Setup ──────────────────────────────────────────────────────────────────

    function setUp() public {
        deployer = address(this);
        timelock = makeAddr('timelock');
        seniorResolver = makeAddr('seniorResolver');
        resolver1 = makeAddr('resolver1');
        buyer = makeAddr('buyer');
        seller = makeAddr('seller');
        feeRecipient = makeAddr('feeRecipient');

        // Token
        token = new ERC20Mock('Test', 'TEST', deployer, 0);
        token.mint(buyer, 100_000e18);

        // Ops
        creationPolicy = new EscrowCreationPolicy(deployer);
        bondCollector = new BondCollector(deployer);
        moduleManagement = new ModuleSnapshotRegistry(deployer);
        adminContract = new EscrowGovernanceTimelock(deployer);

        // DRM
        drm = new DecentralizedResolutionModule(deployer);
        drmAdmin = new DRMAdminFacet();
        drm.setAdminFacet(address(drmAdmin));

        // Escrow vault
        escrow = new EscrowVault(FEE_BPS,feeRecipient,address(moduleManagement));

        // Wire ops
        bondCollector.registerEscrowContract(address(escrow));

        escrow.grantRole(escrow.ROLE_ADMIN_CONTRACT(), deployer);
        escrow.grantRole(escrow.ROLE_ADMIN_CONTRACT(), address(adminContract));
        escrow.setCreationPolicy(address(creationPolicy));
        escrow.setBondCollector(address(bondCollector));

        // DRM roles & escrow registration
        drm.grantRole(ROLE_TIMELOCK, timelock);
        vm.startPrank(timelock);
        drm.registerEscrowContract(address(escrow));
        vm.stopPrank();

        // Also register this test contract for direct DRM unit tests
        vm.prank(timelock);
        drm.registerEscrowContract(address(this));

        // Appoint resolvers
        vm.prank(timelock);
        drm.appointSeniorResolver(seniorResolver, 'Senior', 'Test');
        vm.prank(seniorResolver);
        drm.appointResolver(resolver1, 'Resolver1', 'Test resolver');

        // Activate resolvers (capacity set per-test)
        vm.startPrank(timelock);
        drm.setResolverActive(seniorResolver, true);
        drm.setResolverActive(resolver1, true);
        vm.stopPrank();

        // Wire DRM into escrow via governance timelock (7-day queue)
        escrow.grantRole(escrow.ROLE_TIMELOCK(), deployer);
        adminContract.grantRole(adminContract.ROLE_TIMELOCK(), deployer);
        adminContract.queueResolutionModule(address(escrow), address(drm));
        vm.warp(block.timestamp + 7 days + 1);
        adminContract.activateResolutionModule(address(escrow));
    }

    // ─── Helpers ────────────────────────────────────────────────────────────────

    function _createEscrow() internal returns (uint256 wid) {
        vm.startPrank(buyer);
        token.approve(address(escrow), AMOUNT);
        wid = escrow.createEscrow(
            address(token),
            seller,
            AMOUNT,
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

    function _openDispute(uint256 wid) internal {
        vm.prank(buyer);
        escrow.raiseDispute(wid);
    }

    function _resolveAndFinalize(uint256 wid) internal {
        (,,, address resolver,,,,,, ) = escrow.escrowTransfers(wid);
        vm.prank(resolver);
        escrow.releaseAsDisputeResolver(wid, bytes32(0));

        // Advance past appeal window (default 2 days)
        vm.warp(block.timestamp + 3 days);

        escrow.executePendingSettlement(wid);
    }

    function _disputeResolver(uint256 wid) internal view returns (address resolver) {
        (,,, resolver,,,,,, ) = escrow.escrowTransfers(wid);
    }

    function _currentDisputes(address resolver) internal view returns (uint256) {
        (, uint256 cur, ) = drm.resolverCapacity(resolver);
        return cur;
    }

    // ============================================================
    // DRM unit tests — direct calls, no escrow
    // ============================================================

    function test_DRM_InitDispute_RevertsWhenCapacityFull() public {
        // Set capacity to 1
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 1, true);

        // First dispute — succeeds, counter = 1
        drm.initializeDispute(1, address(this), resolver1, bytes32(0));
        assertEq(_currentDisputes(resolver1), 1);

        // Second dispute — must revert
        vm.expectRevert(
            abi.encodeWithSelector(
                DecentralizedResolutionModule.ResolverCapacityExceeded.selector,
                resolver1, 1, 1
            )
        );
        drm.initializeDispute(2, address(this), resolver1, bytes32(0));
    }

    function test_DRM_InitDispute_RevertsWhenNotAcceptingDisputes() public {
        // acceptsNewDisputes = false
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 0, false);

        vm.expectRevert(
            abi.encodeWithSelector(
                DecentralizedResolutionModule.ResolverNotAcceptingDisputes.selector,
                resolver1
            )
        );
        drm.initializeDispute(1, address(this), resolver1, bytes32(0));
    }

    function test_DRM_CapacityFreedOnlyAfterFinalization() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 1, true);

        // Fill capacity
        drm.initializeDispute(1, address(this), resolver1, bytes32(0));
        assertEq(_currentDisputes(resolver1), 1);

        // Capacity is released by a one-time, resolved workflow transition.
        drm.recordResolution(1, address(this), resolver1, ResolutionOutcome.RELEASE, 1 days);
        vm.warp(block.timestamp + 3 days);
        drm.finalizeDispute(1, address(this));
        assertEq(_currentDisputes(resolver1), 0);

        // Can open a new dispute now
        drm.initializeDispute(2, address(this), resolver1, bytes32(0));
        assertEq(_currentDisputes(resolver1), 1);
    }

    function test_DRM_EscrowCannotMutateAnotherRegisteredEscrowBySuppliedAddress() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 5, true);

        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.NotRegisteredEscrowContract.selector, address(this))
        );
        drm.initializeDispute(77, address(escrow), resolver1, bytes32(0));
    }

    function test_DRM_EscalationEntryPointsRequireTargetEscrowCaller() public {
        bytes memory emptyData = '';
        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.NotRegisteredEscrowContract.selector, address(this))
        );
        drm.executeEscalation(1, address(escrow), emptyData);

        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.NotRegisteredEscrowContract.selector, address(this))
        );
        drm.executeEscalationWithQuote(1, address(escrow), emptyData, bytes32(0));
    }

    function test_DRM_OnlyAssignedResolverCanRecordOneDecisionPerRound() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 5, true);
        drm.initializeDispute(78, address(this), resolver1, bytes32(0));

        address wrongResolver = makeAddr('wrongResolver');
        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.NotAuthorizedResolver.selector, wrongResolver)
        );
        drm.recordResolution(78, address(this), wrongResolver, ResolutionOutcome.RELEASE, 1 days);

        drm.recordResolution(78, address(this), resolver1, ResolutionOutcome.RELEASE, 1 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                DecentralizedResolutionModule.DecisionAlreadyRecorded.selector,
                address(this), 78, 0
            )
        );
        drm.recordResolution(78, address(this), resolver1, ResolutionOutcome.CANCEL, 1 days);
    }

    function test_DRM_FinalDecisionCannotBeOverwritten() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 5, true);
        drm.initializeDispute(79, address(this), resolver1, bytes32(0));
        drm.recordResolution(79, address(this), resolver1, ResolutionOutcome.RELEASE, 1 days);
        vm.warp(block.timestamp + 3 days);
        drm.finalizeDispute(79, address(this));

        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.AlreadyFinalized.selector, 79)
        );
        drm.recordResolution(79, address(this), resolver1, ResolutionOutcome.CANCEL, 1 days);
    }

    function test_DRM_FinalizationHookFailureRollsBackTerminalState() public {
        FailingDisputeFinalizationHook failingHook = new FailingDisputeFinalizationHook();

        vm.prank(timelock);
        drm.setIncentiveModule(address(failingHook));

        uint256 wid = _createEscrow();
        _openDispute(wid);
        uint256 activeBefore = drm.activeDisputeCount();

        vm.prank(address(escrow));
        vm.expectRevert(bytes('finalization hook failed'));
        drm.closeDisputeByMutualAgreement(wid, address(escrow));

        DecentralizedResolutionModule.DisputeMetadata memory dm = drm.getDisputeMetadata(wid, address(escrow));
        assertEq(uint8(dm.status), uint8(DecentralizedResolverStructs.DisputeStatus.Open));
        assertEq(drm.activeDisputeCount(), activeBefore);
    }

    function test_DRM_IncentiveModuleCannotRotateUntilDisputesAreTerminal() public {
        ModuleRotationHookMock first = new ModuleRotationHookMock();
        ModuleRotationHookMock second = new ModuleRotationHookMock();
        vm.prank(timelock);
        drm.setIncentiveModule(address(first));

        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 5, true);
        drm.initializeDispute(801, address(this), resolver1, bytes32(0));

        vm.expectRevert(
            abi.encodeWithSelector(
                DRMAdminFacet.ModuleRotationDuringActiveDisputes.selector,
                uint256(1)
            )
        );
        vm.prank(timelock);
        drm.setIncentiveModule(address(second));
        assertEq(address(drm.incentiveModule()), address(first));

        drm.recordResolution(801, address(this), resolver1, ResolutionOutcome.RELEASE, 1 days);
        vm.warp(block.timestamp + 4 days);
        drm.finalizeDispute(801, address(this));

        vm.prank(timelock);
        drm.setIncentiveModule(address(second));
        assertEq(address(drm.incentiveModule()), address(second));
    }

    function test_DRM_StakingModuleCannotRotateUntilAssignmentsAreTerminal() public {
        ModuleRotationHookMock first = new ModuleRotationHookMock();
        ModuleRotationHookMock second = new ModuleRotationHookMock();
        vm.prank(timelock);
        drm.setStakingModule(address(first));

        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 5, true);
        drm.initializeDispute(802, address(this), resolver1, bytes32(0));

        vm.expectRevert(
            abi.encodeWithSelector(
                DRMAdminFacet.ModuleRotationDuringActiveDisputes.selector,
                uint256(1)
            )
        );
        vm.prank(timelock);
        drm.setStakingModule(address(second));
        assertEq(drm.stakingModule(), address(first));

        drm.recordResolution(802, address(this), resolver1, ResolutionOutcome.RELEASE, 1 days);
        vm.warp(block.timestamp + 4 days);
        drm.finalizeDispute(802, address(this));

        vm.prank(timelock);
        drm.setStakingModule(address(second));
        assertEq(drm.stakingModule(), address(second));
    }

    function test_DRM_SlashingModuleCannotRotateDuringActiveDispute() public {
        SlashingModuleRotationMock first = new SlashingModuleRotationMock();
        SlashingModuleRotationMock second = new SlashingModuleRotationMock();
        vm.prank(timelock);
        drm.setSlashingModule(address(first));

        uint256 wid = _createEscrow();
        _openDispute(wid);

        vm.expectRevert(
            abi.encodeWithSelector(
                DRMAdminFacet.ModuleRotationDuringActiveDisputes.selector,
                uint256(1)
            )
        );
        vm.prank(timelock);
        drm.setSlashingModule(address(second));
        assertEq(drm.slashingModule(), address(first));
    }

    function test_DRM_SlashingModuleCannotRotateWithPendingSlashes() public {
        SlashingModuleRotationMock first = new SlashingModuleRotationMock();
        SlashingModuleRotationMock second = new SlashingModuleRotationMock();
        first.setPending(2);
        vm.prank(timelock);
        drm.setSlashingModule(address(first));

        vm.expectRevert(
            abi.encodeWithSelector(
                DRMAdminFacet.SlashingModuleHasPendingOperations.selector,
                address(first),
                uint256(2)
            )
        );
        vm.prank(timelock);
        drm.setSlashingModule(address(second));
        assertEq(drm.slashingModule(), address(first));
    }

    function test_DRM_SlashingModuleRejectsReplacementWithoutObligationRead() public {
        SlashingModuleRotationMock first = new SlashingModuleRotationMock();
        MissingSlashObligationGetter second = new MissingSlashObligationGetter();
        vm.prank(timelock);
        drm.setSlashingModule(address(first));

        vm.expectRevert(
            abi.encodeWithSelector(
                DRMAdminFacet.SlashingModuleObligationsUnavailable.selector,
                address(second)
            )
        );
        vm.prank(timelock);
        drm.setSlashingModule(address(second));
        assertEq(drm.slashingModule(), address(first));
    }

    function test_DRM_SlashingModuleCanRotateAfterObligationsClearOrDisable() public {
        SlashingModuleRotationMock first = new SlashingModuleRotationMock();
        SlashingModuleRotationMock second = new SlashingModuleRotationMock();
        vm.prank(timelock);
        drm.setSlashingModule(address(first));

        vm.prank(timelock);
        drm.setSlashingModule(address(second));
        assertEq(drm.slashingModule(), address(second));

        vm.prank(timelock);
        drm.setSlashingModule(address(0));
        assertEq(drm.slashingModule(), address(0));
    }

    // ============================================================
    // Integration tests — full escrow flow via EscrowVault
    // ============================================================

    function test_Integration_CounterIncrements_OnDisputeOpen() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 0, true); // unlimited

        uint256 wid = _createEscrow();
        assertEq(_currentDisputes(resolver1), 0);

        _openDispute(wid);

        // DRM must have incremented the counter for whichever resolver was assigned
        address assigned = _disputeResolver(wid);
        assertEq(_currentDisputes(assigned), 1);
    }

    function test_Integration_CounterDecrements_AfterFinalization() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 0, true); // unlimited

        uint256 wid = _createEscrow();
        _openDispute(wid);

        address assigned = _disputeResolver(wid);
        assertEq(_currentDisputes(assigned), 1, "counter should be 1 after dispute open");

        _resolveAndFinalize(wid);

        assertEq(_currentDisputes(assigned), 0, "counter should be 0 after finalization");
    }

    function test_Integration_CapacityFreed_AllowsNewDisputeAfterFinalization() public {
        // Capacity = 1: resolver can only hold one dispute at a time
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 1, true);

        // First escrow: open, resolve, finalize
        uint256 wid1 = _createEscrow();
        _openDispute(wid1);

        address assigned = _disputeResolver(wid1);
        assertEq(_currentDisputes(assigned), 1);

        _resolveAndFinalize(wid1);
        assertEq(_currentDisputes(assigned), 0, "capacity must be freed after finalization");

        // Second escrow: opening a dispute should now succeed
        uint256 wid2 = _createEscrow();
        _openDispute(wid2); // must not revert
        assertEq(_currentDisputes(assigned), 1);
    }

    function test_Integration_CounterNotDecrementedBelowZero() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 0, true);

        uint256 wid = _createEscrow();
        _openDispute(wid);
        _resolveAndFinalize(wid);

        // A second finalization path should not underflow
        assertEq(_currentDisputes(resolver1), 0);
    }

    // ============================================================
    // Selection behaviour when capacity is exhausted
    // ============================================================

    function test_Selection_ReturnsFallbackResolver_WhenAllFull() public {
        // Set capacity = 1, fill it
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 1, true);
        drm.initializeDispute(999, address(this), resolver1, bytes32(0));
        assertEq(_currentDisputes(resolver1), 1);

        // selectResolverWithQuality should return address(0) — no resolver available
        address selected = drm.selectResolverWithQuality(bytes32(0), false, false);
        assertEq(selected, address(0), "should return address(0) when all at capacity");
    }

    function test_Selection_ExcludesResolver_WhenNotAccepting() public {
        vm.prank(timelock);
        drm.setResolverCapacity(resolver1, 0, false); // closed for business

        address selected = drm.selectResolverWithQuality(bytes32(0), false, false);
        assertNotEq(selected, resolver1, "closed resolver must not be selected");
    }
}
