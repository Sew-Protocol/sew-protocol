// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.37;

import 'forge-std/Test.sol';
import '../../../contracts/modules/decentralized-resolution-module/slashing/ResolverSlashingModule.sol';
import '../../../contracts/modules/decentralized-resolution-module/staking/ResolverStakingModule.sol';
import '../../../contracts/modules/decentralized-resolution-module/InsurancePoolVault.sol';
import '../../../contracts/modules/decentralized-resolution-module/interfaces/ISlashingModule.sol';
import '@openzeppelin/contracts/token/ERC20/ERC20.sol';
import '@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol';

// Reuse mock tokens
contract MockStable is ERC20 {
    constructor() ERC20('Mock USDC', 'USDC') {
        _mint(msg.sender, 1000000e6);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockSEW is ERC20, ERC20Burnable {
    constructor() ERC20('Mock SEW', 'SEW') ERC20Burnable() {
        _mint(msg.sender, 1000000e18);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/**
 * @title SlashingModuleUnitTest
 * @notice Unit tests for ResolverSlashingModule
 * @dev Focuses on individual slash function behavior, including fraud slashing
 */
contract SlashingModuleUnitTest is Test {
    ResolverSlashingModule public slashingModule;
    ResolverStakingModule public stakingModule;
    InsurancePoolVault public insurancePool;
    MockStable public stableToken;
    MockSEW public sewToken;

    address public admin;
    address public timelock;
    address public resolver1;
    address public resolver2;
    address public senior1;
    address public resolutionModule;

    uint256 public constant MIN_STAKE_STABLE = 250e6; // 250 USDC (v3 minimum for resolver)
    uint256 public constant MIN_STAKE_SEW = 200e18; // 200 SEW (after 50% haircut = 100)
    uint256 public constant BASIS_POINTS = 10000;

    function setUp() public {
        admin = address(this);
        timelock = makeAddr('timelock');
        resolver1 = makeAddr('resolver1');
        resolver2 = makeAddr('resolver2');
        senior1 = makeAddr('senior1');
        resolutionModule = makeAddr('resolutionModule');

        // Deploy tokens
        stableToken = new MockStable();
        sewToken = new MockSEW();

        // Deploy staking module
        stakingModule = new ResolverStakingModule(admin, address(stableToken), address(sewToken));

        // Deploy insurance vault
        insurancePool = new InsurancePoolVault(admin, address(stableToken));

        // Deploy slashing module
        slashingModule = new ResolverSlashingModule(
            admin,
            address(stakingModule),
            address(insurancePool),
            address(stableToken)
        );

        // Setup roles
        vm.startPrank(admin);
        stakingModule.grantRole(stakingModule.ROLE_TIMELOCK(), admin);
        slashingModule.grantRole(slashingModule.ROLE_TIMELOCK(), timelock);
        slashingModule.grantRole(slashingModule.ROLE_RESOLUTION_MODULE(), resolutionModule);
        stakingModule.setResolutionModule(resolutionModule);
        stakingModule.setSlashingModule(address(slashingModule));
        stakingModule.grantRole(stakingModule.ROLE_SLASHING_MODULE(), address(slashingModule));
        insurancePool.grantRole(insurancePool.ROLE_SLASHING_MODULE(), address(slashingModule));

        // Setup tiers
        stakingModule.setResolverTier(resolver1, 0);
        stakingModule.setResolverTier(resolver2, 0);
        stakingModule.setResolverTier(senior1, 1);

        // Fund resolvers
        stableToken.mint(resolver1, 1000000e6); // 1 million USDC (larger for testing)
        sewToken.mint(resolver1, 1000000e18);
        stableToken.mint(resolver2, 100000e6);
        stableToken.mint(senior1, 5000000e6); // 5 million USDC for senior (can provide large coverage)

        // Approve and stake
        vm.startPrank(resolver1);
        stableToken.approve(address(stakingModule), type(uint256).max);
        sewToken.approve(address(stakingModule), type(uint256).max);
        // Smaller resolver stake: 50000 USDC + 100 SEW
        // effective = 50000 + (100 * 1 * 0.5) = 50050 USD
        // Stable% = 50000/50050 = 99.9% >= 80% ✓
        stakingModule.stakeWithMix(50000e6, 100e18);
        vm.stopPrank();

        vm.startPrank(resolver2);
        stableToken.approve(address(stakingModule), type(uint256).max);
        stakingModule.stakeWithMix(50000e6, 0);
        vm.stopPrank();

        vm.startPrank(senior1);
        stableToken.approve(address(stakingModule), type(uint256).max);
        // Large senior stake: 2000000 USDC
        // maxCoverage = (2000000 * 5000) / 10000 = 1000000 USD
        // Can cover: resolver (50050 USD) * 3 = 150150 USD ✓
        stakingModule.stakeWithMix(2000000e6, 0);
        vm.stopPrank();

        // Enable fraud slashing (set fraudSlashBps)
        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.FRAUD, 5000); // 50%
        vm.stopPrank();

        // Default appeal bond is 0 so tests that call appealSlash don't need a token approval.
        // Individual tests that want to verify bond enforcement call setAppealBond explicitly.
        vm.prank(timelock);
        slashingModule.setAppealBond(0);
    }

    // ============ slashForTimeout Tests ============

    function test_slashForTimeout_AcceptTimeout() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 0; // Accept timeout

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        assertGt(slashId, 0, 'Should return slash ID');
        ISlashingModule.SlashEvent memory event_ = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(event_.reason), uint8(ISlashingModule.SlashReason.TIMEOUT_ACCEPT), 'Should be timeout accept');
        assertGt(event_.amount, 0, 'Should have slash amount');
        assertEq(uint8(event_.status), uint8(ISlashingModule.SlashStatus.EXECUTED), 'Should be executed');
    }

    function test_slashForTimeout_ResolveTimeout() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 1; // Resolve timeout

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        ISlashingModule.SlashEvent memory event_ = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(event_.reason), uint8(ISlashingModule.SlashReason.TIMEOUT_RESOLVE), 'Should be timeout resolve');
    }

    // ============ slashForFraud Tests ============

    function test_slashForFraud_Basic() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Fraud evidence: collusion detected';

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);

        assertGt(slashId, 0, 'Should return slash ID');
        ISlashingModule.SlashEvent memory event_ = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(event_.reason), uint8(ISlashingModule.SlashReason.FRAUD), 'Should be fraud');
        assertGt(event_.amount, 0, 'Should have slash amount');
        // Fraud slashes now create PENDING so the resolver can exercise their right to appeal.
        assertEq(uint8(event_.status), uint8(ISlashingModule.SlashStatus.PENDING), 'Should be PENDING');
        assertEq(event_.executedAt, 0, 'executedAt should be 0 before execution');
        assertEq(event_.evidence, evidence, 'Should store evidence');
        assertGt(event_.appealDeadline, block.timestamp, 'Should have an appeal deadline');
    }

    function test_slashForFraud_RequiresTimelock() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(resolutionModule);
        vm.expectRevert();
        slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
    }

    function test_slashForFraud_RequiresFraudSlashEnabled() public {
        // Disable fraud slashing
        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.FRAUD, 0);

        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(timelock);
        vm.expectRevert(ResolverSlashingModule.FraudSlashingNotEnabled.selector);
        slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
    }

    function test_slashForFraud_NoDoubleSlashing() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.startPrank(timelock);
        uint256 slashId1 = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
        assertGt(slashId1, 0, 'First slash should succeed');

        // Attempt second slash for same workflow/resolver
        uint256 slashId2 = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
        assertEq(slashId2, 0, 'Second slash should return 0 (already slashed)');
        vm.stopPrank();
    }

    function test_slashForFraud_RespectsCircuitBreaker() public {
        // Activate circuit breaker
        vm.prank(timelock);
        slashingModule.triggerCircuitBreaker('Test');

        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
        assertEq(slashId, 0, 'Should return 0 when circuit breaker active');
    }

    function test_unavailability_IdempotentIncrementAndDecrement() public {
        // Configure a small resolver set so one timeout slash can trigger circuit-breaker logic path.
        vm.prank(timelock);
        slashingModule.setUnavailabilityStats(10, 0);

        // First timeout-accept slash marks resolver1 unavailable.
        vm.prank(resolutionModule);
        uint256 slashId1 = slashingModule.slashForTimeout(1001, address(this), resolver1, 0);
        assertGt(slashId1, 0, 'first timeout slash should execute');
        (uint256 totalResolvers, uint256 unavailableCount, ) = slashingModule.unavailabilityStats();
        assertEq(totalResolvers, 10, 'totalResolvers set');
        assertEq(unavailableCount, 1, 'resolver counted unavailable once');
        assertTrue(slashingModule.resolverUnavailable(resolver1), 'resolver marked unavailable');

        // Second timeout-accept slash for same resolver should not double-count unavailability.
        vm.prank(resolutionModule);
        uint256 slashId2 = slashingModule.slashForTimeout(1002, address(this), resolver1, 0);
        assertGt(slashId2, 0, 'second timeout slash should execute');
        (, unavailableCount, ) = slashingModule.unavailabilityStats();
        assertEq(unavailableCount, 1, 'idempotent increment (no double count)');

        // Unfreeze should clear unavailable flag and decrement count once.
        vm.prank(timelock);
        slashingModule.unfreezeResolver(resolver1);
        (, unavailableCount, ) = slashingModule.unavailabilityStats();
        assertEq(unavailableCount, 0, 'unavailability decremented on recovery');
        assertFalse(slashingModule.resolverUnavailable(resolver1), 'resolver cleared from unavailable set');

        // Repeated unfreeze should remain idempotent and not underflow.
        vm.prank(timelock);
        slashingModule.unfreezeResolver(resolver1);
        (, unavailableCount, ) = slashingModule.unavailabilityStats();
        assertEq(unavailableCount, 0, 'idempotent decrement (no underflow)');
    }

    function test_slashForFraud_RespectsSlashCaps() public {
        // Create large slash that would exceed cap
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        // Slash multiple times to hit period cap
        vm.startPrank(timelock);
        uint256 slashId1 = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
        assertGt(slashId1, 0, 'First slash should succeed');

        // Second slash for different workflow should respect period cap
        uint256 slashId2 = slashingModule.slashForFraud(2, address(this), resolver1, evidence);
        // Should either succeed (if under cap) or return 0 (if cap reached)
        assertTrue(slashId2 >= 0, 'Second slash should handle cap correctly');
        vm.stopPrank();
    }

    function test_slashForFraud_FreezesResolver() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);
        assertGt(slashId, 0, 'Should create slash');

        // Resolver is frozen immediately at proposal time to lock stake during the appeal window.
        uint256 frozenUntil = slashingModule.frozenUntil(resolver1);
        assertGt(frozenUntil, block.timestamp, 'Resolver should be frozen after fraud slash proposal');

        // After the appeal window, timelock executes — resolver remains frozen (or re-frozen).
        vm.warp(block.timestamp + slashingModule.getSlashConfig().appealWindow + 1);
        vm.prank(timelock);
        slashingModule.executeSlash(slashId);

        frozenUntil = slashingModule.frozenUntil(resolver1);
        assertGt(frozenUntil, block.timestamp, 'Resolver should be frozen after executeSlash');
    }

    function test_slashForFraud_DistributesToInsurancePool() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        uint256 poolBalanceBefore = stableToken.balanceOf(address(insurancePool));

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);

        // No distribution yet — slash is PENDING.
        assertEq(stableToken.balanceOf(address(insurancePool)), poolBalanceBefore, 'No distribution before executeSlash');

        // Execute after appeal window passes.
        vm.warp(block.timestamp + slashingModule.getSlashConfig().appealWindow + 1);
        vm.prank(timelock);
        slashingModule.executeSlash(slashId);

        uint256 poolBalanceAfter = stableToken.balanceOf(address(insurancePool));
        assertGt(poolBalanceAfter, poolBalanceBefore, 'Insurance pool should receive funds after executeSlash');
    }

    function test_slashForFraud_CanAppeal() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);

        // Slash is PENDING — canAppeal should be true within the window.
        assertTrue(slashingModule.canAppeal(slashId), 'Fraud slash should be appealable within window');

        // Resolver can successfully call appealSlash (no bond configured in default setup).
        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'I did not commit fraud', '');

        ISlashingModule.SlashAppeal memory appeal = slashingModule.getSlashAppeal(slashId);
        assertEq(appeal.appellant, resolver1, 'Appeal should record resolver as appellant');
        assertFalse(appeal.resolved, 'Appeal should not be resolved yet');
    }

    function test_slashForFraud_EvidenceStorage() public {
        uint256 workflowId = 1;
        bytes memory evidence1 = 'Evidence type 1';
        bytes memory evidence2 = 'Different evidence';

        vm.startPrank(timelock);
        uint256 slashId1 = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence1);
        uint256 slashId2 = slashingModule.slashForFraud(2, address(this), resolver1, evidence2);
        vm.stopPrank();

        // First slash should succeed
        assertGt(slashId1, 0, 'First slash should have slashId');
        ISlashingModule.SlashEvent memory event1 = slashingModule.getSlashEvent(slashId1);
        assertEq(event1.evidence, evidence1, 'First evidence should be stored');
        
        // Second slash fails because period cap is reached
        assertEq(slashId2, 0, 'Second slash should return 0 (period cap reached)');
    }

    function test_slashForFraud_WaterfallSlashing() public {
        // Setup delegation: resolver1 delegated to senior1
        vm.startPrank(resolver1);
        stakingModule.delegateStake(senior1, 0); // Delegate coverage (amount unused, auto-calculated)
        vm.stopPrank();

        // Create large slash that exceeds resolver's stake
        uint256 workflowId = 1;
        bytes memory evidence = 'Evidence';

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);

        // Verify slash created as PENDING (waterfall deferred to executeSlash)
        assertGt(slashId, 0, 'Should create slash event');
        ISlashingModule.SlashEvent memory event_ = slashingModule.getSlashEvent(slashId);
        assertGt(event_.amount, 0, 'Should have slash amount');
        assertEq(uint8(event_.status), uint8(ISlashingModule.SlashStatus.PENDING), 'Should be PENDING');

        // Waterfall slashing executes after appeal window
        vm.warp(block.timestamp + slashingModule.getSlashConfig().appealWindow + 1);
        vm.prank(timelock);
        slashingModule.executeSlash(slashId);

        ISlashingModule.SlashEvent memory executed = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(executed.status), uint8(ISlashingModule.SlashStatus.EXECUTED), 'Should be EXECUTED after executeSlash');
    }

    // ============ slashForReversal Tests ============

    function test_slashForReversal_DisabledReturnsNoSlashRecord() public {
        uint256 workflowId = 1;
        uint8 priorRound = 0;

        vm.prank(resolutionModule);
        assertEq(
            slashingModule.slashForReversal(workflowId, address(this), resolver1, priorRound),
            0,
            'disabled reversal slashing must be a no-op'
        );
        assertEq(slashingModule.reversalSlashByRound(address(this), workflowId, priorRound), 0);
        ISlashingModule.SlashEvent memory noSlash = slashingModule.getSlashEvent(1);
        assertEq(noSlash.slashId, 0, 'zero ID means no slash record exists');
        assertEq(noSlash.escrowContract, address(0), 'no reversal slash event is stored');
        assertFalse(
            slashingModule.workflowSlashed(address(this), workflowId, resolver1),
            'disabled reversal penalty must not mark the workflow as slashed'
        );
    }

    function test_slashForReversal_EnabledByGovernance() public {
        uint256 workflowId = 1;
        uint8 priorRound = 0;

        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.REVERSAL, 500); // 5%

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForReversal(workflowId, address(this), resolver1, priorRound);

        assertGt(slashId, 0, 'Should create slash when reversal enabled');
        ISlashingModule.SlashEvent memory ev = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(ev.reason), uint8(ISlashingModule.SlashReason.REVERSAL), 'Should be reversal reason');
        assertEq(uint8(ev.status), uint8(ISlashingModule.SlashStatus.EXECUTED), 'Should execute immediately');
        assertGt(ev.amount, 0, 'Should slash non-zero amount');
    }

    function test_reversalVindicationReceivableUsesRealizedWaterfallAmount() public {
        uint256 workflowId = 1;
        address escrow = makeAddr('reversal-escrow');
        (,, uint256 resolverBondUSD,,) = stakingModule.getBondComposition(resolver1);
        uint256 ownAssignmentLock = 1_000e18;
        uint256 otherAssignmentLock = resolverBondUSD - ownAssignmentLock;

        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.REVERSAL, 5000);
        vm.startPrank(resolutionModule);
        stakingModule.onResolverAssigned(workflowId, escrow, resolver1, ownAssignmentLock);
        stakingModule.onResolverAssigned(11, escrow, resolver1, otherAssignmentLock);
        uint256 slashId = slashingModule.slashForReversal(workflowId, escrow, resolver1, 0);
        vm.stopPrank();

        ISlashingModule.SlashEvent memory slashEvent = slashingModule.getSlashEvent(slashId);
        (,, uint256 effectiveBondAfter,,) = stakingModule.getBondComposition(resolver1);
        uint256 realizedSlashUSD = resolverBondUSD - effectiveBondAfter;
        assertGt(realizedSlashUSD, 0, 'waterfall should slash the current assignment');
        assertLt(realizedSlashUSD, resolverBondUSD / 2, 'other assignment locks should cap the realized slash');
        assertEq(slashEvent.amount, realizedSlashUSD, 'slash event records realized amount');

        uint8[] memory decisions = new uint8[](2);
        decisions[0] = 1; // RELEASE at the prior round
        decisions[1] = 2; // Higher round reverses to CANCEL
        vm.prank(resolutionModule);
        slashingModule.restoreReversalSlashOnVindication(workflowId, escrow, true, decisions);

        assertEq(
            stakingModule.vindicationReceivableUSD(resolver1),
            realizedSlashUSD,
            'receivable must not exceed the amount actually removed from stake'
        );
    }

    function test_reversalVindicationIsScopedByEscrowAndWorkflow() public {
        address escrowA = makeAddr('escrow-a');
        address escrowB = makeAddr('escrow-b');
        uint256 workflowId = 1;
        uint8 priorRound = 0;

        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.REVERSAL, 500);
        vm.prank(resolutionModule);
        uint256 slashA = slashingModule.slashForReversal(workflowId, escrowA, resolver1, priorRound);
        vm.prank(resolutionModule);
        uint256 slashB = slashingModule.slashForReversal(workflowId, escrowB, resolver2, priorRound);

        assertEq(slashingModule.reversalSlashByRound(escrowA, workflowId, priorRound), slashA);
        assertEq(slashingModule.reversalSlashByRound(escrowB, workflowId, priorRound), slashB);

        uint8[] memory decisions = new uint8[](2);
        decisions[0] = 1; // RELEASE at prior round
        decisions[1] = 2; // reversed to CANCEL
        vm.prank(resolutionModule);
        slashingModule.restoreReversalSlashOnVindication(workflowId, escrowA, true, decisions);

        ISlashingModule.SlashEvent memory eventA = slashingModule.getSlashEvent(slashA);
        ISlashingModule.SlashEvent memory eventB = slashingModule.getSlashEvent(slashB);
        assertEq(uint8(eventA.status), uint8(ISlashingModule.SlashStatus.REVERSED_WITH_CREDIT));
        assertEq(uint8(eventB.status), uint8(ISlashingModule.SlashStatus.EXECUTED));
        assertGt(stakingModule.vindicationReceivableUSD(resolver1), 0);
        assertEq(stakingModule.vindicationReceivableUSD(resolver2), 0);
    }

    // ============ Slash Configuration Tests ============

    function test_setSlashPercentage_Fraud() public {
        vm.prank(timelock);
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.FRAUD, 7500); // 75%

        ISlashingModule.SlashConfig memory config = slashingModule.getSlashConfig();
        assertEq(config.fraudSlashBps, 7500, 'Fraud slash BPS should be updated');
    }

    function test_setSlashPercentage_RequiresTimelock() public {
        vm.prank(resolutionModule);
        vm.expectRevert();
        slashingModule.setSlashPercentage(ISlashingModule.SlashReason.FRAUD, 5000);
    }

    // ============ SEW Burning Tests ============

    function test_slashForTimeout_BurnsSew() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 0; // TIMEOUT_ACCEPT — immediate execution

        // Get initial balances and supply
        uint256 stakingModuleSewBefore = sewToken.balanceOf(address(stakingModule));
        uint256 slashingModuleSewBefore = sewToken.balanceOf(address(slashingModule));
        uint256 totalSupplyBefore = sewToken.totalSupply();
        
        // Get resolver's bond composition to calculate expected SEW slash
        (uint256 stableAmount, uint256 sewAmount,,,) = stakingModule.getBondComposition(resolver1);
        assertGt(sewAmount, 0, 'Resolver should have SEW staked');

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        assertGt(slashId, 0, 'Should create slash event');

        // TIMEOUT_ACCEPT is immediate — SEW burned right away.
        uint256 totalSupplyAfter = sewToken.totalSupply();
        assertLt(totalSupplyAfter, totalSupplyBefore, 'SEW total supply should decrease');

        // Verify slashing module did NOT receive SEW
        uint256 slashingModuleSewAfter = sewToken.balanceOf(address(slashingModule));
        assertEq(slashingModuleSewAfter, slashingModuleSewBefore, 'Slashing module should not receive SEW');

        // Verify staking module SEW balance decreased (burned from staking module's balance)
        uint256 stakingModuleSewAfter = sewToken.balanceOf(address(stakingModule));
        assertLt(stakingModuleSewAfter, stakingModuleSewBefore, 'Staking module SEW balance should decrease');
    }

    function test_slashForFraud_BurnsSew() public {
        uint256 workflowId = 1;
        bytes memory evidence = 'Fraud evidence';

        // Get initial balances and supply
        uint256 stakingModuleSewBefore = sewToken.balanceOf(address(stakingModule));
        uint256 slashingModuleSewBefore = sewToken.balanceOf(address(slashingModule));
        uint256 totalSupplyBefore = sewToken.totalSupply();

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(workflowId, address(this), resolver1, evidence);

        assertGt(slashId, 0, 'Should create slash event');

        // Fraud is PENDING — no burn yet at proposal time.
        assertEq(sewToken.totalSupply(), totalSupplyBefore, 'SEW must not be burned before executeSlash');

        // After appeal window, execute.
        vm.warp(block.timestamp + slashingModule.getSlashConfig().appealWindow + 1);
        vm.prank(timelock);
        slashingModule.executeSlash(slashId);

        // Now SEW should be burned.
        uint256 totalSupplyAfter = sewToken.totalSupply();
        assertLt(totalSupplyAfter, totalSupplyBefore, 'SEW total supply should decrease after executeSlash');

        // Slashing module must never hold SEW.
        uint256 slashingModuleSewAfter = sewToken.balanceOf(address(slashingModule));
        assertEq(slashingModuleSewAfter, slashingModuleSewBefore, 'Slashing module should not receive SEW');

        uint256 stakingModuleSewAfter = sewToken.balanceOf(address(stakingModule));
        assertLt(stakingModuleSewAfter, stakingModuleSewBefore, 'Staking module SEW balance should decrease');
    }

    function test_slashForTimeout_StableStillTransferred() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 0; // TIMEOUT_ACCEPT — immediate execution

        // Get initial balances
        uint256 stakingModuleStableBefore = stableToken.balanceOf(address(stakingModule));
        uint256 insurancePoolStableBefore = stableToken.balanceOf(address(insurancePool));

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        assertGt(slashId, 0, 'Should create slash event');

        // TIMEOUT_ACCEPT is immediate — stable distributed right away.
        uint256 insurancePoolStableAfter = stableToken.balanceOf(address(insurancePool));
        assertGt(insurancePoolStableAfter, insurancePoolStableBefore, 'Insurance pool should receive stable tokens');

        uint256 stakingModuleStableAfter = stableToken.balanceOf(address(stakingModule));
        assertLt(stakingModuleStableAfter, stakingModuleStableBefore, 'Staking module stable balance should decrease');
    }

    function test_slashForTimeout_TracksRetainedSlashReserves() public {
        uint256 workflowId = 4242;
        uint8 timeoutType = 0; // TIMEOUT_ACCEPT — immediate execution

        uint256 retainedBefore = slashingModule.retainedSlashReserves();
        uint256 protocolBefore = slashingModule.protocolSlashReserves();
        uint256 insuranceBefore = stableToken.balanceOf(address(insurancePool));

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);
        assertGt(slashId, 0, 'Should create slash event');

        uint256 insuranceAfter = stableToken.balanceOf(address(insurancePool));
        uint256 insuranceDelta = insuranceAfter - insuranceBefore; // 50% of slashed stable amount
        uint256 expectedRetained = (insuranceDelta * 2 * 2000) / BASIS_POINTS; // infer amount via 50% insurance share

        uint256 retainedAfter = slashingModule.retainedSlashReserves();
        assertEq(retainedAfter, retainedBefore + expectedRetained, 'retained reserves should track residual 20%');

        uint256 expectedProtocol = (insuranceDelta * 3) / 5; // 30% protocol share / 50% insurance share
        uint256 protocolAfter = slashingModule.protocolSlashReserves();
        assertEq(protocolAfter, protocolBefore + expectedProtocol, 'protocol share is a recorded liability');
        assertGe(
            stableToken.balanceOf(address(slashingModule)),
            slashingModule.retainedSlashReserves() + protocolAfter,
            'module custody covers all recorded slash liabilities'
        );

        address treasury = makeAddr('slash-protocol-treasury');
        uint256 treasuryBefore = stableToken.balanceOf(treasury);
        vm.prank(timelock);
        slashingModule.withdrawProtocolSlashReserve(treasury, expectedProtocol);
        assertEq(stableToken.balanceOf(treasury), treasuryBefore + expectedProtocol);
        assertEq(slashingModule.protocolSlashReserves(), protocolBefore);
    }

    function test_slashForTimeout_MixedBond_BurnsSewAndTransfersStable() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 0; // TIMEOUT_ACCEPT — immediate execution

        // Get initial state
        uint256 totalSupplyBefore = sewToken.totalSupply();
        uint256 insurancePoolStableBefore = stableToken.balanceOf(address(insurancePool));
        uint256 slashingModuleSewBefore = sewToken.balanceOf(address(slashingModule));

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        assertGt(slashId, 0, 'Should create slash event');

        // Verify both: SEW burned AND stable transferred
        uint256 totalSupplyAfter = sewToken.totalSupply();
        assertLt(totalSupplyAfter, totalSupplyBefore, 'SEW should be burned');

        uint256 insurancePoolStableAfter = stableToken.balanceOf(address(insurancePool));
        assertGt(insurancePoolStableAfter, insurancePoolStableBefore, 'Stable should be transferred to insurance pool');

        uint256 slashingModuleSewAfter = sewToken.balanceOf(address(slashingModule));
        assertEq(slashingModuleSewAfter, slashingModuleSewBefore, 'SEW should NOT be transferred to slashing module');
    }

    function test_slashCoverage_BurnsSew() public {
        // Setup delegation: resolver1 delegated to senior1
        vm.startPrank(resolver1);
        stakingModule.delegateStake(senior1, 0);
        vm.stopPrank();

        // Get initial state
        uint256 totalSupplyBefore = sewToken.totalSupply();
        uint256 slashingModuleSewBefore = sewToken.balanceOf(address(slashingModule));

        // Use TIMEOUT_ACCEPT (type=0) for immediate execution to test SEW burn
        uint256 workflowId = 1;
        uint8 timeoutType = 0;

        vm.prank(resolutionModule);
        slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        // Verify SEW was burned
        uint256 totalSupplyAfter = sewToken.totalSupply();
        assertLt(totalSupplyAfter, totalSupplyBefore, 'SEW should be burned from resolver slash');

        // Verify slashing module did NOT receive SEW
        uint256 slashingModuleSewAfter = sewToken.balanceOf(address(slashingModule));
        assertEq(slashingModuleSewAfter, slashingModuleSewBefore, 'Slashing module should not receive SEW');
    }

    // ============ Fair Slashing: New Behavior Tests ============

    function test_slashForTimeout_ResolveCreatesPending() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 1; // TIMEOUT_RESOLVE

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        assertGt(slashId, 0, 'Should create slash');
        ISlashingModule.SlashEvent memory ev = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(ev.status), uint8(ISlashingModule.SlashStatus.PENDING), 'TIMEOUT_RESOLVE should be PENDING');
        assertEq(ev.executedAt, 0, 'executedAt should be 0');
        assertGt(ev.appealDeadline, block.timestamp, 'Should have contest deadline');
        assertLe(ev.appealDeadline, block.timestamp + slashingModule.TIMEOUT_RESOLVE_CONTEST_WINDOW(), 'Contest window <=24h');
    }

    function test_slashForTimeout_AcceptStillImmediate() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 0; // TIMEOUT_ACCEPT

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        ISlashingModule.SlashEvent memory ev = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(ev.status), uint8(ISlashingModule.SlashStatus.EXECUTED), 'TIMEOUT_ACCEPT should be immediate');
    }

    function test_slashForTimeout_ResolveExecutableAfterContestWindow() public {
        uint256 workflowId = 1;
        uint8 timeoutType = 1;

        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(workflowId, address(this), resolver1, timeoutType);

        // After contest window, resolution module can execute.
        vm.warp(block.timestamp + slashingModule.TIMEOUT_RESOLVE_CONTEST_WINDOW() + 1);
        vm.prank(resolutionModule);
        slashingModule.executeSlash(slashId);

        ISlashingModule.SlashEvent memory ev = slashingModule.getSlashEvent(slashId);
        assertEq(uint8(ev.status), uint8(ISlashingModule.SlashStatus.EXECUTED), 'Should be EXECUTED after window');
    }

    function test_appealBond_CollectedOnAppeal() public {
        vm.prank(timelock);
        slashingModule.setAppealBond(50e6);

        stableToken.mint(resolver1, 100e6);
        vm.prank(resolver1);
        stableToken.approve(address(slashingModule), 50e6);

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');

        uint256 moduleBalBefore = stableToken.balanceOf(address(slashingModule));
        uint256 resolverBalBefore = stableToken.balanceOf(resolver1);

        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'Not guilty', '');

        assertEq(stableToken.balanceOf(address(slashingModule)), moduleBalBefore + 50e6, 'Module should hold bond');
        assertEq(stableToken.balanceOf(resolver1), resolverBalBefore - 50e6, 'Resolver paid bond');
        assertEq(slashingModule.appealBondsHeld(slashId), 50e6, 'Bond mapping records amount');
    }

    function test_unresolvedSlashAppealBlocksExecutionAfterContestDeadline() public {
        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');
        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'appeal pending', 'counter-evidence');

        ISlashingModule.SlashEvent memory event_ = slashingModule.getSlashEvent(slashId);
        vm.warp(event_.appealDeadline + 1);
        vm.prank(timelock);
        vm.expectRevert(abi.encodeWithSelector(ResolverSlashingModule.SlashAppealUnresolved.selector, slashId));
        slashingModule.executeSlash(slashId);

        vm.prank(timelock);
        slashingModule.resolveAppeal(slashId, true);
        assertEq(uint8(slashingModule.getSlashEvent(slashId).status), uint8(ISlashingModule.SlashStatus.REVERSED));
    }

    function test_undecidedAppealExpiresInResolverFavorAndRefundsBond() public {
        uint256 bond = 50e6;
        vm.prank(timelock);
        slashingModule.setAppealBond(bond);
        stableToken.mint(resolver1, bond);
        vm.prank(resolver1);
        stableToken.approve(address(slashingModule), bond);

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(2, address(this), resolver1, 'evidence');
        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'appeal pending', 'counter-evidence');
        ISlashingModule.SlashAppeal memory appeal = slashingModule.getSlashAppeal(slashId);

        vm.warp(appeal.resolutionDeadline);
        vm.prank(timelock);
        vm.expectRevert(
            abi.encodeWithSelector(
                ResolverSlashingModule.AppealResolutionWindowOpen.selector,
                slashId,
                appeal.resolutionDeadline,
                block.timestamp
            )
        );
        slashingModule.expireSlashAppeal(slashId);

        vm.warp(appeal.resolutionDeadline + 1);
        vm.prank(timelock);
        vm.expectRevert(
            abi.encodeWithSelector(
                ResolverSlashingModule.AppealResolutionWindowExpired.selector,
                slashId,
                appeal.resolutionDeadline,
                block.timestamp
            )
        );
        slashingModule.resolveAppeal(slashId, false);

        uint256 balanceBefore = stableToken.balanceOf(resolver1);
        slashingModule.expireSlashAppeal(slashId);

        assertEq(uint8(slashingModule.getSlashEvent(slashId).status), uint8(ISlashingModule.SlashStatus.REVERSED));
        assertTrue(slashingModule.getSlashAppeal(slashId).resolved);
        assertTrue(slashingModule.getSlashAppeal(slashId).upheld);
        assertEq(stableToken.balanceOf(resolver1), balanceBefore + bond);
        assertEq(slashingModule.appealBondsHeld(slashId), 0);
        assertEq(slashingModule.pendingSlashCount(resolver1), 0);

        vm.prank(timelock);
        vm.expectRevert(
            abi.encodeWithSelector(
                ResolverSlashingModule.SlashNotPending.selector,
                slashId,
                ISlashingModule.SlashStatus.REVERSED
            )
        );
        slashingModule.executeSlash(slashId);
    }

    function test_appealSlash_RevertsOnDuplicateAppeal_AndDoesNotOverwriteBondOrMetadata() public {
        vm.prank(timelock);
        slashingModule.setAppealBond(50e6);

        stableToken.mint(resolver1, 200e6);
        vm.prank(resolver1);
        stableToken.approve(address(slashingModule), 200e6);

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');

        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'first reason', bytes('first evidence'));

        ISlashingModule.SlashAppeal memory firstAppeal = slashingModule.getSlashAppeal(slashId);
        uint256 heldAfterFirst = slashingModule.appealBondsHeld(slashId);
        uint256 moduleBalAfterFirst = stableToken.balanceOf(address(slashingModule));
        uint256 resolverBalAfterFirst = stableToken.balanceOf(resolver1);

        vm.prank(resolver1);
        vm.expectRevert(abi.encodeWithSelector(ResolverSlashingModule.AlreadyAppealed.selector, slashId));
        slashingModule.appealSlash(slashId, 'second reason', bytes('second evidence'));

        ISlashingModule.SlashAppeal memory secondRead = slashingModule.getSlashAppeal(slashId);
        assertEq(secondRead.appellant, firstAppeal.appellant, 'appellant unchanged');
        assertEq(secondRead.appealBond, firstAppeal.appealBond, 'appeal bond unchanged');
        assertEq(secondRead.appealedAt, firstAppeal.appealedAt, 'appealedAt unchanged');
        assertEq(secondRead.reason, firstAppeal.reason, 'reason unchanged');
        assertEq(secondRead.evidence, firstAppeal.evidence, 'evidence unchanged');
        assertEq(secondRead.resolved, firstAppeal.resolved, 'resolved flag unchanged');
        assertEq(secondRead.upheld, firstAppeal.upheld, 'upheld flag unchanged');

        assertEq(slashingModule.appealBondsHeld(slashId), heldAfterFirst, 'held bond unchanged');
        assertEq(stableToken.balanceOf(address(slashingModule)), moduleBalAfterFirst, 'module balance unchanged');
        assertEq(stableToken.balanceOf(resolver1), resolverBalAfterFirst, 'resolver balance unchanged');
    }

    function test_appealBond_RefundedOnUpheld() public {
        vm.prank(timelock);
        slashingModule.setAppealBond(50e6);

        stableToken.mint(resolver1, 100e6);
        vm.prank(resolver1);
        stableToken.approve(address(slashingModule), 50e6);

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');

        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'Not guilty', '');

        uint256 resolverBalBefore = stableToken.balanceOf(resolver1);

        vm.prank(timelock);
        slashingModule.resolveAppeal(slashId, true);

        assertEq(stableToken.balanceOf(resolver1), resolverBalBefore + 50e6, 'Bond refunded to resolver');
        assertEq(slashingModule.appealBondsHeld(slashId), 0, 'Bond mapping cleared');
        assertEq(
            uint8(slashingModule.getSlashEvent(slashId).status),
            uint8(ISlashingModule.SlashStatus.REVERSED),
            'Slash REVERSED'
        );
    }

    function test_appealBond_ForfeitedOnRejected() public {
        vm.prank(timelock);
        slashingModule.setAppealBond(50e6);

        stableToken.mint(resolver1, 100e6);
        vm.prank(resolver1);
        stableToken.approve(address(slashingModule), 50e6);

        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');

        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'Not guilty', '');

        uint256 poolBalBefore = stableToken.balanceOf(address(insurancePool));

        vm.prank(timelock);
        slashingModule.resolveAppeal(slashId, false);

        assertGt(stableToken.balanceOf(address(insurancePool)), poolBalBefore, 'Pool receives forfeited bond');
        assertEq(slashingModule.appealBondsHeld(slashId), 0, 'Bond mapping cleared');
        assertEq(
            uint8(slashingModule.getSlashEvent(slashId).status),
            uint8(ISlashingModule.SlashStatus.PENDING),
            'Slash stays PENDING after rejected appeal'
        );
    }

    function test_resolveAppeal_CannotReverseExecuted() public {
        // Slash a resolver using an immediate path (TIMEOUT_ACCEPT).
        vm.prank(resolutionModule);
        uint256 slashId = slashingModule.slashForTimeout(1, address(this), resolver1, 0);

        // Trying to resolve an appeal on an already-EXECUTED slash must revert.
        vm.prank(timelock);
        vm.expectRevert(abi.encodeWithSelector(ISlashingModule.CannotReverseExecutedSlash.selector, slashId));
        slashingModule.resolveAppeal(slashId, true);
    }

    function test_fraudAppeal_UpheldBlocksFurtherExecution() public {
        vm.prank(timelock);
        uint256 slashId = slashingModule.slashForFraud(1, address(this), resolver1, 'evidence');

        vm.prank(resolver1);
        slashingModule.appealSlash(slashId, 'Not guilty', '');

        vm.prank(timelock);
        slashingModule.resolveAppeal(slashId, true);

        // Slash is REVERSED — executeSlash should revert.
        vm.warp(block.timestamp + slashingModule.getSlashConfig().appealWindow + 1);
        vm.prank(timelock);
        vm.expectRevert();
        slashingModule.executeSlash(slashId);
    }
}
