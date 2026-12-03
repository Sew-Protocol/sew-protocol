// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import "../interfaces/ISlashingModule.sol";
import '../interfaces/IStakingModule.sol';
import '../libraries/BondValuationLibrary.sol';
import '@openzeppelin/contracts/access/AccessControl.sol';
import '@openzeppelin/contracts/utils/ReentrancyGuard.sol';
import '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';

/**
 * @notice Minimal interface for burnable ERC20 tokens
 * @dev Used for burning SEW tokens when slashed
 */
interface IERC20Burnable {
    function burn(uint256 amount) external;
}

/**
 * @title ResolverStakingModule
 * @notice Real staking implementation for DR v3 with immutable collateral policy
 * @dev Key Features:
 *      - ERC20 stablecoin staking (primary)
 *      - SEW token staking (custody, non-transferable while bonded)
 *      - Optional stable-only collateral policy for restricted deployments
 *      - Unbonding delays: 14 days (resolvers), 21 days (seniors)
 *      - Delegation coverage: M=3 multiplier, U=50% utilization
 *      - Coverage accounting: reservedCoverage <= availableCoverage
 *
 * Security Properties:
 *      1. The selected immutable mix policy always holds
 *      2. Reserved coverage never exceeds available coverage
 *      3. Withdrawals cannot bypass freeze/unbond delays
 *      4. Senior coverage only exposed after resolver exhausted
 */
contract ResolverStakingModule is IStakingModule, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using BondValuationLibrary for *;

    // ============ Custom Errors ============
    error ZeroAddress(string field);
    error NoStake(address resolver);
    error ContractPaused();
    error ZeroStakeAmount();
    error InvalidBondMix(uint256 stableBps, uint256 sewBps);
    error BelowMinimumStake(address resolver, uint256 effectiveBond, uint256 minimumStake, uint8 tier);
    error ResolverFrozen(address resolver);
    error InsufficientStableBalance(address resolver, uint256 available, uint256 required);
    error InsufficientSEWBalance(address resolver, uint256 available, uint256 required);
    error NotActive(address resolver, StakeStatus status);
    error UnbondRequestPending(address resolver);
    error StakeLockedInDisputes(address resolver, uint256 lockedAmount);
    error CoverageAlreadyReserved(address resolver, uint256 reservedAmount);
    error MustUndelegateFirst(address resolver);
    error RemainingBondInvalidMix(uint256 stableBps, uint256 sewBps);
    error BelowMinimumAfterUnbond(address resolver, uint256 remainingBond, uint256 minimumStake, uint8 tier);
    error NoUnbondRequest(address resolver);
    error UnbondDelayNotPassed(address resolver, uint256 availableAt, uint256 currentTime);
    error CannotDelegateToSelf(address resolver);
    error OnlyResolversCanDelegate(address junior, uint8 tier);
    error MustDelegateToSenior(address senior, uint8 tier);
    error AlreadyDelegated(address junior);
    error JuniorNotActive(address junior, StakeStatus status);
    error SeniorNotActive(address senior, StakeStatus status);
    error InsufficientSeniorCoverage(address senior, uint256 available, uint256 required);
    error NotDelegated(address junior);
    error WrongSenior(address junior, address expected, address actual);
    error InsufficientAvailableStake(address resolver, uint256 available, uint256 required);
    error InsufficientBond(address resolver, uint256 effectiveBond, uint256 required);
    error InvalidTier(uint8 tier, uint8 maxTier);
    error ResolverHasPendingSlash(address resolver);
    error StakeAlreadyLocked(address escrowContract, uint256 workflowId, address resolver);
    error StakeAssignmentAlreadyActive(address escrowContract, uint256 workflowId, address resolver);
    error StakeAssignmentNotActive(address escrowContract, uint256 workflowId, address resolver);
    error StakeAssignmentBackingDeficit(address resolver);
    error ActiveResolutionAssignments(uint256 activeAssignments);
    error PendingSlashingOperations(uint256 pendingOperations);
    error ZeroModuleAddress();

    // ============ Constants ============

    bytes32 public constant ROLE_TIMELOCK = keccak256('ROLE_TIMELOCK');
    bytes32 public constant ROLE_RESOLUTION_MODULE = keccak256('ROLE_RESOLUTION_MODULE');
    bytes32 public constant ROLE_SLASHING_MODULE = keccak256('ROLE_SLASHING_MODULE');

    uint256 public constant PRECISION = 1e18;
    uint256 public constant BASIS_POINTS = 10000;

    // Mix policy is immutable per deployment.
    uint256 public immutable MIN_STABLE_BPS;
    uint256 public immutable MAX_SEW_BPS;
    bool public immutable stableOnlyCollateral;

    // Unbonding delays
    uint256 public constant RESOLVER_UNBOND_DELAY = 14 days;
    uint256 public constant SENIOR_UNBOND_DELAY = 21 days;

    // Coverage parameters
    uint256 public constant COVERAGE_MULTIPLIER = 3; // M = 3x
    uint256 public constant UTILIZATION_BPS = 5000; // U = 50%

    // Capacity limits (v3)
    uint256 public constant MAX_ESCROW_PER_L0_CASE = 2000e18; // $2,000 max escrow per L0 case (18 decimals)
    uint256 public constant CAPACITY_MULTIPLIER = 4; // Max escrow = 4× resolverBond

    // Haircut for SEW
    uint256 public constant SEW_HAIRCUT_BPS = 5000; // 50% haircut

    // Token decimals
    uint8 public constant STABLE_DECIMALS = 6; // USDC
    uint8 public constant SEW_DECIMALS = 18; // SEW

    // ============ State Variables ============

    IERC20 public stableToken; // USDC or other stablecoin
    IERC20 public sewToken; // Protocol token

    bool public paused;

    // Minimum stakes per tier
    mapping(uint8 => uint256) public minimumStakes; // tier => min effective bond USD (18 decimals)

    // Bond composition per resolver
    struct BondComposition {
        uint256 stableAmount; // Amount of stablecoin staked
        uint256 sewAmount; // Amount of SEW staked
        uint256 effectiveBondUSD; // Cached effective bond value (18 decimals)
        uint256 lastUpdated; // Last time bond was updated
    }
    mapping(address => BondComposition) public resolverBonds;

    // Vindication liabilities are not custody-backed stake and never contribute
    // to capacity, withdrawals, or the resolver's effective bond.
    mapping(address => uint256) public vindicationReceivableUSD;

    // Stake status tracking
    mapping(address => StakeStatus) public stakeStatus;

    // Unbonding requests
    struct UnbondRequest {
        uint256 stableAmount;
        uint256 sewAmount;
        uint256 availableAt;
        bool exists;
    }
    mapping(address => UnbondRequest) public unbondRequests;

    // Coverage tracking (for seniors)
    mapping(address => uint256) public reservedCoverage; // Senior => total coverage reserved by juniors

    // Delegation tracking (junior => senior)
    struct DelegationRecord {
        address senior;
        uint256 coverageAmount; // Amount of coverage reserved from senior
        uint256 delegatedAt;
        bool active;
    }
    mapping(address => DelegationRecord) public delegations;

    // Reverse mapping (senior => list of juniors)
    mapping(address => address[]) public seniorDelegates;
    mapping(address => mapping(address => uint256)) public seniorDelegateIndex;

    // Tier tracking
    mapping(address => uint8) public resolverTier; // 0 = resolver, 1 = senior

    // Locked stake tracking (for active disputes)
    mapping(address => mapping(uint256 => mapping(address => uint256))) public lockedStakes; // escrowContract => workflowId => resolver => locked amount
    mapping(address => uint256) public totalLockedStake; // Total locked across all disputes

    // Lifecycle assignment tracking is separate from the monetary lock so zero-value
    // assignments are still single-use and module rotation can prove quiescence.
    mapping(address => mapping(uint256 => mapping(address => bool))) public activeStakeAssignments;
    uint256 public activeResolutionAssignments;
    address public resolutionModule;

    // Slashing module reference (for freeze checks)
    address public slashingModule;

    // ============ Events ============

    event BondDeposited(
        address indexed resolver,
        uint256 stableAmount,
        uint256 sewAmount,
        uint256 effectiveBondUSD
    );
    event BondWithdrawn(address indexed resolver, uint256 stableAmount, uint256 sewAmount);
    event VindicationReceivableRecorded(address indexed resolver, uint256 amountUSD, uint256 totalReceivableUSD);
    event UnbondRequested(
        address indexed resolver,
        uint256 stableAmount,
        uint256 sewAmount,
        uint256 availableAt
    );
    event UnbondCancelled(address indexed resolver);
    event CoverageReserved(address indexed junior, address indexed senior, uint256 amount);
    event CoverageReleased(address indexed junior, address indexed senior, uint256 amount);
    event BondRevalued(address indexed resolver, uint256 oldBond, uint256 newBond);
    event TierUpdated(address indexed resolver, uint8 oldTier, uint8 newTier);
    event BondSlashed(
        address indexed resolver,
        uint256 stableSlashed,
        uint256 sewSlashed,
        uint256 totalSlashed
    );
    event CoverageSlashed(address indexed senior, uint256 amount, address indexed slashedFor);

    // ============ Initialization ============

    constructor(address initialOwner, address _stableToken, address _sewToken, bool _stableOnlyCollateral) {
        if (_stableToken == address(0)) revert ZeroAddress('stableToken');
        if (_sewToken == address(0)) revert ZeroAddress('sewToken');

        // OpenZeppelin best practice: Grant DEFAULT_ADMIN_ROLE to deployer
        // Deployment scripts will transfer this to TimelockController
        _grantRole(DEFAULT_ADMIN_ROLE, initialOwner);

        stableToken = IERC20(_stableToken);
        sewToken = IERC20(_sewToken);
        stableOnlyCollateral = _stableOnlyCollateral;
        MIN_STABLE_BPS = _stableOnlyCollateral ? BASIS_POINTS : 8000;
        MAX_SEW_BPS = _stableOnlyCollateral ? 0 : 2000;

        paused = false;

        // Set default minimum stakes (v3 launch-safe defaults)
        // Resolver: min $250, suggested operating bond $500
        minimumStakes[0] = 250e18; // Resolver: 250 USD (min)
        // Senior: min $25,000, recommended $50,000-$100,000
        minimumStakes[1] = 25000e18; // Senior: 25,000 USD (min)
    }

    // ============ Core Staking Functions ============

    /**
     * @notice Stake (interface compatibility - defaults to stable only)
     * @param amount Amount to stake (assumed to be stable)
     */
    function stake(uint256 amount) external {
        stakeWithMix(amount, 0);
    }

    /**
     * @notice Request unstake (interface compatibility)
     * @param amount Amount to unstake (withdraws proportionally from stable/SEW)
     */
    function requestUnstake(uint256 amount) external {
        address resolver = _msgSender();
        BondComposition storage bond = resolverBonds[resolver];

        // Calculate proportional withdrawal
        uint256 totalBond = bond.stableAmount + bond.sewAmount;
        if (totalBond == 0) revert NoStake(resolver);

        uint256 stableAmount = (bond.stableAmount * amount) / totalBond;
        uint256 sewAmount = (bond.sewAmount * amount) / totalBond;

        requestUnstakeWithMix(stableAmount, sewAmount);
    }

    /**
     * @notice Deposit a resolver bond under this deployment's collateral policy
     * @param stableAmount Amount of stablecoin to deposit
     * @param sewAmount Amount of SEW to deposit
     * @dev Stable-only deployments reject nonzero SEW; mixed deployments retain
     *      the existing 80/20 rule with a 50% SEW haircut.
     */
    function stakeWithMix(uint256 stableAmount, uint256 sewAmount) public nonReentrant {
        if (paused) revert ContractPaused();
        if (stableAmount == 0 && sewAmount == 0) revert ZeroStakeAmount();

        address resolver = _msgSender();
        BondComposition storage bond = resolverBonds[resolver];

        // Calculate new total amounts
        uint256 newStableTotal = bond.stableAmount + stableAmount;
        uint256 newSewTotal = bond.sewAmount + sewAmount;

        // Check the resulting composition and effective bond.
        (bool valid, uint256 stablePct, uint256 sewPct) = BondValuationLibrary.checkBondMix(
            newStableTotal,
            newSewTotal,
            PRECISION, // SEW price = $1 (oracle-free, conservative)
            SEW_HAIRCUT_BPS,
            STABLE_DECIMALS,
            SEW_DECIMALS
        );
        if (stableOnlyCollateral && newSewTotal != 0) {
            revert InvalidBondMix(stablePct, sewPct);
        }
        if (!valid) revert InvalidBondMix(stablePct, sewPct);

        // Calculate effective bond value
        uint256 effectiveBond = BondValuationLibrary.calculateEffectiveBondUSD(
            newStableTotal,
            newSewTotal,
            PRECISION, // SEW price = $1
            SEW_HAIRCUT_BPS,
            STABLE_DECIMALS,
            SEW_DECIMALS
        );

        // Check minimum stake for tier
        uint8 tier = resolverTier[resolver];
        if (effectiveBond < minimumStakes[tier]) {
            revert BelowMinimumStake(resolver, effectiveBond, minimumStakes[tier], tier);
        }

        // Transfer tokens
        if (stableAmount > 0) {
            stableToken.safeTransferFrom(resolver, address(this), stableAmount);
        }
        if (sewAmount > 0) {
            sewToken.safeTransferFrom(resolver, address(this), sewAmount);
        }

        // Update bond
        bond.stableAmount = newStableTotal;
        bond.sewAmount = newSewTotal;
        bond.effectiveBondUSD = effectiveBond;
        bond.lastUpdated = block.timestamp;

        // Update status
        if (stakeStatus[resolver] == StakeStatus.UNSTAKING) {
            stakeStatus[resolver] = StakeStatus.ACTIVE;
            delete unbondRequests[resolver];
        } else if (stakeStatus[resolver] != StakeStatus.ACTIVE) {
            stakeStatus[resolver] = StakeStatus.ACTIVE;
        }

        emit StakeDeposited(resolver, stableAmount, effectiveBond);
        emit BondDeposited(resolver, stableAmount, sewAmount, effectiveBond);
    }

    /**
     * @notice Request unbonding (starts delay timer)
     * @param stableAmount Amount of stable to unbond
     * @param sewAmount Amount of SEW to unbond
     * @dev Cannot unbond if coverage is reserved or stake is locked
     */
    function requestUnstakeWithMix(uint256 stableAmount, uint256 sewAmount) public nonReentrant {
        if (paused) revert ContractPaused();
        if (stableAmount == 0 && sewAmount == 0) revert ZeroStakeAmount();

        address resolver = _msgSender();

        // CRITICAL: Check if resolver has pending slash
        if (slashingModule != address(0) && ISlashingModule(address(slashingModule)).hasPendingSlash(resolver)) revert ResolverHasPendingSlash(resolver);

        // CRITICAL: Check if resolver is frozen (recent slash)
        if (isResolverFrozen(resolver)) revert ResolverFrozen(resolver);

        BondComposition storage bond = resolverBonds[resolver];

        if (bond.stableAmount < stableAmount) revert InsufficientStableBalance(resolver, bond.stableAmount, stableAmount);
        if (bond.sewAmount < sewAmount) revert InsufficientSEWBalance(resolver, bond.sewAmount, sewAmount);
        if (stakeStatus[resolver] != StakeStatus.ACTIVE) revert NotActive(resolver, stakeStatus[resolver]);
        if (unbondRequests[resolver].exists) revert UnbondRequestPending(resolver);

        // Check if resolver has locked stakes
        if (totalLockedStake[resolver] > 0) revert StakeLockedInDisputes(resolver, totalLockedStake[resolver]);

        // Check if resolver is a senior with reserved coverage
        if (resolverTier[resolver] == 1) {
            if (reservedCoverage[resolver] > 0) revert CoverageAlreadyReserved(resolver, reservedCoverage[resolver]);
        }

        // Check if resolver is a junior with delegation
        if (delegations[resolver].active) {
            revert MustUndelegateFirst(resolver);
        }

        // Calculate remaining bond after unbond
        uint256 remainingStable = bond.stableAmount - stableAmount;
        uint256 remainingSew = bond.sewAmount - sewAmount;

        if (stableOnlyCollateral && remainingSew != 0) {
            revert RemainingBondInvalidMix(0, 0);
        }

        // If not withdrawing everything, check mix is still valid
        if (remainingStable > 0 || remainingSew > 0) {
            (bool valid, , ) = BondValuationLibrary.checkBondMix(
                remainingStable,
                remainingSew,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
            if (!valid) revert RemainingBondInvalidMix(0, 0); // Mix validation failed

            // Check remaining bond meets minimum
            uint256 remainingBond = BondValuationLibrary.calculateEffectiveBondUSD(
                remainingStable,
                remainingSew,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
            uint8 tierCheck = resolverTier[resolver];
            if (remainingBond < minimumStakes[tierCheck]) {
                revert BelowMinimumAfterUnbond(resolver, remainingBond, minimumStakes[tierCheck], tierCheck);
            }
        }

        // Calculate unbond delay based on tier
        uint8 tier = resolverTier[resolver];
        uint256 delay = (tier == 1) ? SENIOR_UNBOND_DELAY : RESOLVER_UNBOND_DELAY;
        uint256 availableAt = block.timestamp + delay;

        // Create unbond request
        unbondRequests[resolver] = UnbondRequest({
            stableAmount: stableAmount,
            sewAmount: sewAmount,
            availableAt: availableAt,
            exists: true
        });

        stakeStatus[resolver] = StakeStatus.UNSTAKING;

        emit UnstakeRequested(resolver, stableAmount + sewAmount, availableAt);
        emit UnbondRequested(resolver, stableAmount, sewAmount, availableAt);
    }

    /**
     * @notice Cancel unbonding request
     */
    function cancelUnstake() external nonReentrant {
        address resolver = _msgSender();
        if (!unbondRequests[resolver].exists) revert NoUnbondRequest(resolver);

        uint256 amount = unbondRequests[resolver].stableAmount + unbondRequests[resolver].sewAmount;

        delete unbondRequests[resolver];
        stakeStatus[resolver] = StakeStatus.ACTIVE;

        emit UnstakeCancelled(resolver, amount);
        emit UnbondCancelled(resolver);
    }

    /**
     * @notice Complete unbonding after delay
     */
    function completeUnstake() external nonReentrant {
        address resolver = _msgSender();

        // CRITICAL: Check if resolver has pending slash
        if (slashingModule != address(0) && ISlashingModule(address(slashingModule)).hasPendingSlash(resolver)) revert ResolverHasPendingSlash(resolver);

        // CRITICAL: Check if resolver is frozen (recent slash)
        if (isResolverFrozen(resolver)) revert ResolverFrozen(resolver);

        UnbondRequest storage request = unbondRequests[resolver];

        if (!request.exists) revert NoUnbondRequest(resolver);
        if (block.timestamp < request.availableAt) {
            revert UnbondDelayNotPassed(resolver, request.availableAt, block.timestamp);
        }

        uint256 stableAmount = request.stableAmount;
        uint256 sewAmount = request.sewAmount;

        BondComposition storage bond = resolverBonds[resolver];

        // Update bond
        bond.stableAmount -= stableAmount;
        bond.sewAmount -= sewAmount;

        // Recalculate effective bond
        if (bond.stableAmount > 0 || bond.sewAmount > 0) {
            bond.effectiveBondUSD = BondValuationLibrary.calculateEffectiveBondUSD(
                bond.stableAmount,
                bond.sewAmount,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
        } else {
            bond.effectiveBondUSD = 0;
            stakeStatus[resolver] = StakeStatus.ACTIVE; // Reset to active (no stake)
        }
        bond.lastUpdated = block.timestamp;

        // Transfer tokens
        if (stableAmount > 0) {
            stableToken.safeTransfer(resolver, stableAmount);
        }
        if (sewAmount > 0) {
            sewToken.safeTransfer(resolver, sewAmount);
        }

        // Clear unbond request
        delete unbondRequests[resolver];

        emit StakeWithdrawn(resolver, stableAmount + sewAmount, bond.effectiveBondUSD);
        emit BondWithdrawn(resolver, stableAmount, sewAmount);
    }

    // ============ Delegation Functions (Coverage) ============

    /**
     * @notice Junior delegates to senior for coverage (M=3, U=0.5)
     * @param senior Senior resolver to delegate to
     * @dev Junior needs coverage = juniorBond × M
     *      Senior provides coverage = seniorBond × U
     */
    function delegateStake(
        address senior,
        uint256 /* amount - unused, calculated automatically */
    ) external nonReentrant {
        if (paused) revert ContractPaused();

        address junior = _msgSender();

        // CRITICAL: Check if junior has pending slash
        if (slashingModule != address(0) && ISlashingModule(address(slashingModule)).hasPendingSlash(junior)) revert ResolverHasPendingSlash(junior);

        // CRITICAL: Check if junior is frozen
        if (isResolverFrozen(junior)) revert ResolverFrozen(junior);

        if (junior == senior) revert CannotDelegateToSelf(junior);
        if (resolverTier[junior] != 0) revert OnlyResolversCanDelegate(junior, resolverTier[junior]);
        if (resolverTier[senior] != 1) revert MustDelegateToSenior(senior, resolverTier[senior]);
        if (delegations[junior].active) revert AlreadyDelegated(junior);
        if (stakeStatus[junior] != StakeStatus.ACTIVE) revert JuniorNotActive(junior, stakeStatus[junior]);
        if (stakeStatus[senior] != StakeStatus.ACTIVE) revert SeniorNotActive(senior, stakeStatus[senior]);

        // Calculate required coverage for junior
        BondComposition storage juniorBond = resolverBonds[junior];
        uint256 requiredCoverage = juniorBond.effectiveBondUSD * COVERAGE_MULTIPLIER;

        // Check senior has available coverage
        BondComposition storage seniorBond = resolverBonds[senior];
        uint256 seniorMaxCoverage = BondValuationLibrary.calculateMaxCoverage(
            seniorBond.effectiveBondUSD,
            UTILIZATION_BPS
        );
        uint256 seniorAvailableCoverage = seniorMaxCoverage - reservedCoverage[senior];

        if (seniorAvailableCoverage < requiredCoverage) {
            revert InsufficientSeniorCoverage(senior, seniorAvailableCoverage, requiredCoverage);
        }

        // Reserve coverage
        reservedCoverage[senior] += requiredCoverage;

        // Record delegation
        delegations[junior] = DelegationRecord({
            senior: senior,
            coverageAmount: requiredCoverage,
            delegatedAt: block.timestamp,
            active: true
        });

        // Add to senior's delegate list
        seniorDelegateIndex[senior][junior] = seniorDelegates[senior].length;
        seniorDelegates[senior].push(junior);

        emit StakeDelegated(junior, senior, requiredCoverage);
        emit CoverageReserved(junior, senior, requiredCoverage);
    }

    /**
     * @notice Junior undelegates from senior
     */
    function undelegateStake(address senior, uint256 /* amount - unused */) external nonReentrant {
        address junior = _msgSender();

        // CRITICAL: Check if resolver has pending slash
        if (slashingModule != address(0) && ISlashingModule(address(slashingModule)).hasPendingSlash(junior)) revert ResolverHasPendingSlash(junior);

        // CRITICAL: Check if resolver is frozen
        if (isResolverFrozen(junior)) revert ResolverFrozen(junior);

        DelegationRecord storage delegation = delegations[junior];

        if (!delegation.active) revert NotDelegated(junior);
        if (delegation.senior != senior) revert WrongSenior(junior, delegation.senior, senior);

        // Check junior has no locked stakes
        if (totalLockedStake[junior] > 0) revert StakeLockedInDisputes(junior, totalLockedStake[junior]);

        uint256 coverageAmount = delegation.coverageAmount;

        // Release coverage
        reservedCoverage[senior] -= coverageAmount;

        // Remove from senior's delegate list
        uint256 index = seniorDelegateIndex[senior][junior];
        uint256 lastIndex = seniorDelegates[senior].length - 1;

        if (index != lastIndex) {
            address lastDelegate = seniorDelegates[senior][lastIndex];
            seniorDelegates[senior][index] = lastDelegate;
            seniorDelegateIndex[senior][lastDelegate] = index;
        }

        seniorDelegates[senior].pop();
        delete seniorDelegateIndex[senior][junior];

        // Clear delegation
        delete delegations[junior];

        emit StakeUndelegated(junior, senior, coverageAmount);
        emit CoverageReleased(junior, senior, coverageAmount);
    }

    // ============ Lifecycle Hooks (Called by Resolution Module) ============

    /**
     * @notice Lock stake when resolver is assigned to dispute
     * @param workflowId Dispute ID
     * @param escrowContract Address of the vault
     * @param resolver Resolver address
     * @param stakeRequired Amount of stake required for this dispute (if 0, uses tier minimum)
     */
    function onResolverAssigned(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        uint256 stakeRequired
    ) external onlyRole(ROLE_RESOLUTION_MODULE) {
        if (activeStakeAssignments[escrowContract][workflowId][resolver]) {
            revert StakeAssignmentAlreadyActive(escrowContract, workflowId, resolver);
        }
        // Lock minimum stake for tier if not specified
        uint256 lockAmount = stakeRequired;
        if (lockAmount == 0) {
            uint8 tier = resolverTier[resolver];
            lockAmount = minimumStakes[tier];
        }

        // Check resolver has sufficient available stake
        BondComposition storage bond = resolverBonds[resolver];
        uint256 availableStake = bond.effectiveBondUSD - totalLockedStake[resolver];
        if (availableStake < lockAmount) revert InsufficientAvailableStake(resolver, availableStake, lockAmount);

        // Lock stake
        lockedStakes[escrowContract][workflowId][resolver] = lockAmount;
        totalLockedStake[resolver] += lockAmount;
        activeStakeAssignments[escrowContract][workflowId][resolver] = true;
        activeResolutionAssignments++;

        emit StakeLocked(resolver, lockAmount, workflowId, 'Assignment');
    }

    /**
     * @notice Unlock stake when resolution is finalized
     * @param workflowId Dispute ID
     * @param escrowContract Address of the vault
     * @param resolver Resolver address
     */
    function onResolutionFinalized(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        bool outcome
    ) external onlyRole(ROLE_RESOLUTION_MODULE) {
        outcome;
        _releaseAssignment(workflowId, escrowContract, resolver);
        uint256 lockedAmount = lockedStakes[escrowContract][workflowId][resolver];

        if (lockedAmount > 0) {
            // Unlock stake
            totalLockedStake[resolver] -= lockedAmount;
            delete lockedStakes[escrowContract][workflowId][resolver];

            emit StakeUnlocked(resolver, lockedAmount, workflowId);
        }
    }

    /**
     * @notice Unlock stake when dispute is escalated
     * @param workflowId Dispute ID
     * @param escrowContract Address of the vault
     * @param resolver Prior round resolver
     */
    function onDisputeEscalated(
        uint256 workflowId,
        address escrowContract,
        address resolver
    ) external onlyRole(ROLE_RESOLUTION_MODULE) {
        _releaseAssignment(workflowId, escrowContract, resolver);
        uint256 lockedAmount = lockedStakes[escrowContract][workflowId][resolver];

        if (lockedAmount > 0) {
            // Unlock stake from prior resolver
            totalLockedStake[resolver] -= lockedAmount;
            delete lockedStakes[escrowContract][workflowId][resolver];

            emit StakeUnlocked(resolver, lockedAmount, workflowId);
        }
    }

    /**
     * @notice Lock stake for specific duration (manual lock)
     */
    function lockStake(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        uint256 amount,
        uint256 duration
    ) external onlyRole(ROLE_RESOLUTION_MODULE) {
        duration;
        if (lockedStakes[escrowContract][workflowId][resolver] != 0) {
            revert StakeAlreadyLocked(escrowContract, workflowId, resolver);
        }
        BondComposition storage bond = resolverBonds[resolver];
        uint256 availableStake = bond.effectiveBondUSD - totalLockedStake[resolver];
        if (availableStake < amount) revert InsufficientAvailableStake(resolver, availableStake, amount);

        lockedStakes[escrowContract][workflowId][resolver] = amount;
        totalLockedStake[resolver] += amount;

        emit StakeLocked(resolver, amount, workflowId, 'Manual lock');
    }

    function _releaseAssignment(uint256 workflowId, address escrowContract, address resolver) internal {
        if (!activeStakeAssignments[escrowContract][workflowId][resolver]) {
            revert StakeAssignmentNotActive(escrowContract, workflowId, resolver);
        }
        delete activeStakeAssignments[escrowContract][workflowId][resolver];
        activeResolutionAssignments--;
    }

    /**
     * @notice Unlock stake (manual unlock)
     */
    function unlockStake(
        uint256 workflowId,
        address escrowContract,
        address resolver
    ) external onlyRole(ROLE_RESOLUTION_MODULE) {
        uint256 lockedAmount = lockedStakes[escrowContract][workflowId][resolver];

        if (lockedAmount > 0) {
            totalLockedStake[resolver] -= lockedAmount;
            delete lockedStakes[escrowContract][workflowId][resolver];

            emit StakeUnlocked(resolver, lockedAmount, workflowId);
        }
    }

    // ============ Query Functions ============

    /**
     * @notice Get stake info for resolver
     */
    function getStakeInfo(address resolver) external view returns (StakeInfo memory info) {
        BondComposition storage bond = resolverBonds[resolver];
        DelegationRecord storage delegation = delegations[resolver];

        uint256 availableStake = bond.effectiveBondUSD > totalLockedStake[resolver]
            ? bond.effectiveBondUSD - totalLockedStake[resolver]
            : 0;

        info = StakeInfo({
            totalStake: bond.effectiveBondUSD,
            availableStake: availableStake,
            lockedStake: totalLockedStake[resolver],
            delegatedFrom: delegation.active ? delegation.coverageAmount : 0,
            delegatedTo: reservedCoverage[resolver],
            slashedAmount: 0, // Not implemented yet
            unstakeRequestedAt: unbondRequests[resolver].exists
                ? unbondRequests[resolver].availableAt
                : 0,
            unstakeAmount: unbondRequests[resolver].exists
                ? unbondRequests[resolver].stableAmount + unbondRequests[resolver].sewAmount
                : 0,
            status: stakeStatus[resolver]
        });
    }

    /**
     * @notice Check if resolver has sufficient stake
     */
    function isStakeSufficient(
        address resolver,
        uint256 required
    ) external view returns (bool sufficient) {
        BondComposition storage bond = resolverBonds[resolver];
        uint256 availableStake = bond.effectiveBondUSD > totalLockedStake[resolver]
            ? bond.effectiveBondUSD - totalLockedStake[resolver]
            : 0;

        sufficient = availableStake >= required;
    }

    /**
     * @notice Get available stake (not locked)
     */
    function getAvailableStake(address resolver) external view returns (uint256 available) {
        BondComposition storage bond = resolverBonds[resolver];
        available = bond.effectiveBondUSD > totalLockedStake[resolver]
            ? bond.effectiveBondUSD - totalLockedStake[resolver]
            : 0;
    }

    /**
     * @notice Get total effective stake (including delegation coverage)
     */
    function getEffectiveStake(address resolver) external view returns (uint256 effective) {
        BondComposition storage bond = resolverBonds[resolver];
        DelegationRecord storage delegation = delegations[resolver];

        effective = bond.effectiveBondUSD;

        // Add coverage from senior if delegated
        if (delegation.active) {
            effective += delegation.coverageAmount;
        }
    }

    /**
     * @notice Get delegation info
     */
    function getDelegationInfo(
        address delegator,
        address delegatee
    ) external view returns (DelegationInfo memory info) {
        DelegationRecord storage delegation = delegations[delegator];

        if (delegation.active && delegation.senior == delegatee) {
            info = DelegationInfo({
                delegator: delegator,
                delegatee: delegatee,
                amount: delegation.coverageAmount,
                delegatedAt: delegation.delegatedAt,
                active: true
            });
        } else {
            info = DelegationInfo({
                delegator: delegator,
                delegatee: delegatee,
                amount: 0,
                delegatedAt: 0,
                active: false
            });
        }
    }

    /**
     * @notice Get active delegation for a delegator
     */
    function getActiveDelegation(
        address delegator
    ) external view returns (DelegationInfo memory info) {
        DelegationRecord storage delegation = delegations[delegator];

        if (delegation.active && delegation.senior != address(0)) {
            info = DelegationInfo({
                delegator: delegator,
                delegatee: delegation.senior,
                amount: delegation.coverageAmount,
                delegatedAt: delegation.delegatedAt,
                active: true
            });
        } else {
            info = DelegationInfo({
                delegator: delegator,
                delegatee: address(0),
                amount: 0,
                delegatedAt: 0,
                active: false
            });
        }
    }

    /**
     * @notice Get minimum stake for tier
     */
    function getMinimumStake(uint8 tier) external view returns (uint256 minimum) {
        return minimumStakes[tier];
    }

    /**
     * @notice Get max escrow per L0 case for a resolver (v3 capacity limit)
     * @param resolver Resolver address
     * @return maxEscrow Max escrow value (18 decimals) = min($2,000, 4× resolverBond)
     * @dev v3: Capacity gating forces high-value cases to flow only to resolvers with higher bond
     */
    function getMaxEscrowPerCase(address resolver) external view returns (uint256 maxEscrow) {
        BondComposition storage bond = resolverBonds[resolver];
        uint256 bondBasedLimit = bond.effectiveBondUSD * CAPACITY_MULTIPLIER;
        maxEscrow = bondBasedLimit < MAX_ESCROW_PER_L0_CASE ? bondBasedLimit : MAX_ESCROW_PER_L0_CASE;
        return maxEscrow;
    }

    /**
     * @notice Get stake token (returns stable token)
     */
    function getStakeToken() external view returns (address token) {
        return address(stableToken);
    }

    /**
     * @notice Check if paused
     */
    function isPaused() external view returns (bool) {
        return paused;
    }

    /**
     * @notice Get bond composition
     */
    function getBondComposition(
        address resolver
    )
        external
        view
        returns (
            uint256 stableAmount,
            uint256 sewAmount,
            uint256 effectiveBondUSD,
            uint256 stablePct,
            uint256 sewPct
        )
    {
        BondComposition storage bond = resolverBonds[resolver];
        stableAmount = bond.stableAmount;
        sewAmount = bond.sewAmount;
        effectiveBondUSD = bond.effectiveBondUSD;

        if (effectiveBondUSD > 0) {
            (, stablePct, sewPct) = BondValuationLibrary.checkBondMix(
                stableAmount,
                sewAmount,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
        }
    }

    /**
     * @notice Get senior's coverage stats
     */
    function getSeniorCoverageStats(
        address senior
    )
        external
        view
        returns (
            uint256 maxCoverage,
            uint256 reservedCoverageAmount,
            uint256 availableCoverage,
            uint256 numDelegates
        )
    {
        BondComposition storage bond = resolverBonds[senior];
        maxCoverage = BondValuationLibrary.calculateMaxCoverage(
            bond.effectiveBondUSD,
            UTILIZATION_BPS
        );
        reservedCoverageAmount = reservedCoverage[senior];
        availableCoverage = maxCoverage > reservedCoverageAmount
            ? maxCoverage - reservedCoverageAmount
            : 0;
        numDelegates = seniorDelegates[senior].length;
    }

    // ============ Slashing Functions ============

    /**
     * @notice Slash resolver's bond (called by slashing module)
     * @param resolver Address of resolver to slash
     * @param amount Amount to slash (in USD, 18 decimals)
     * @return stableSlashed Amount of stable slashed
     * @return sewSlashed Amount of SEW slashed
     */
    function slash(
        address resolver,
        uint256 amount
    ) external onlyRole(ROLE_SLASHING_MODULE) returns (uint256 stableSlashed, uint256 sewSlashed) {
        uint256 freeStake = resolverBonds[resolver].effectiveBondUSD > totalLockedStake[resolver]
            ? resolverBonds[resolver].effectiveBondUSD - totalLockedStake[resolver]
            : 0;
        if (amount > freeStake) amount = freeStake;
        return _slashBond(resolver, amount);
    }

    function slashForAssignment(
        address resolver,
        uint256 amount,
        address escrowContract,
        uint256 workflowId
    ) external onlyRole(ROLE_SLASHING_MODULE) returns (uint256 stableSlashed, uint256 sewSlashed) {
        uint256 assignmentLock = lockedStakes[escrowContract][workflowId][resolver];
        uint256 totalLocked = totalLockedStake[resolver];
        uint256 effectiveBefore = resolverBonds[resolver].effectiveBondUSD;
        uint256 freeBefore = effectiveBefore > totalLocked ? effectiveBefore - totalLocked : 0;
        uint256 otherAssignmentsLocked = totalLocked - assignmentLock;
        uint256 maxSlashable = effectiveBefore > otherAssignmentsLocked
            ? effectiveBefore - otherAssignmentsLocked
            : 0;
        if (amount > maxSlashable) amount = maxSlashable;
        (stableSlashed, sewSlashed) = _slashBond(resolver, amount);

        // Free stake is consumed first. Reduce only this assignment's lock for
        // any realized loss beyond free stake; preserve other workflow locks.
        uint256 newEffectiveBond = resolverBonds[resolver].effectiveBondUSD;
        uint256 realizedLoss = effectiveBefore - newEffectiveBond;
        if (realizedLoss > freeBefore) {
            uint256 reduction = realizedLoss - freeBefore;
            if (reduction > assignmentLock) revert StakeAssignmentBackingDeficit(resolver);
            lockedStakes[escrowContract][workflowId][resolver] = assignmentLock - reduction;
            totalLockedStake[resolver] = totalLocked - reduction;
        }
    }

    function _slashBond(
        address resolver,
        uint256 amount
    ) internal returns (uint256 stableSlashed, uint256 sewSlashed) {
        BondComposition storage bond = resolverBonds[resolver];

        // Clamp amount to available bond (prevents underflow after multiple slashes)
        if (amount > bond.effectiveBondUSD) {
            amount = bond.effectiveBondUSD;
        }
        if (bond.effectiveBondUSD == 0 || amount == 0) {
            revert InsufficientBond(resolver, bond.effectiveBondUSD, amount);
        }

        // Calculate proportional slash from stable and SEW
        uint256 totalBond = bond.effectiveBondUSD;

        // Calculate proportional slash from stable and SEW
        // Slash proportionally based on effective bond value
        if (totalBond > 0) {
            // Calculate stable slash (in stable's native units, then convert)
            uint256 stableValueUSD = BondValuationLibrary.calculateEffectiveBondUSD(
                bond.stableAmount,
                0,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );

            if (stableValueUSD > 0 && bond.stableAmount > 0) {
                // Proportional: stableSlashed = (stableValueUSD / totalBond) * amount
                // Convert back to stable units
                stableSlashed = (bond.stableAmount * amount) / totalBond;
                if (stableSlashed > bond.stableAmount) stableSlashed = bond.stableAmount;
            }

            if (bond.sewAmount > 0) {
                // SEW value = totalBond - stableValueUSD
                uint256 sewValueUSD = totalBond - stableValueUSD;
                if (sewValueUSD > 0) {
                    sewSlashed = (bond.sewAmount * amount) / totalBond;
                    if (sewSlashed > bond.sewAmount) sewSlashed = bond.sewAmount;
                }
            }
        }

        // Update bond
        bond.stableAmount -= stableSlashed;
        bond.sewAmount -= sewSlashed;

        // Recalculate effectiveBondUSD from remaining amounts (ensures consistency)
        if (bond.stableAmount > 0 || bond.sewAmount > 0) {
            bond.effectiveBondUSD = BondValuationLibrary.calculateEffectiveBondUSD(
                bond.stableAmount,
                bond.sewAmount,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
        } else {
            bond.effectiveBondUSD = 0;
        }

        bond.lastUpdated = block.timestamp;

        // Transfer slashed stable to slashing module
        if (stableSlashed > 0) {
            if (slashingModule == address(0)) revert ZeroAddress('slashingModule');
            stableToken.safeTransfer(slashingModule, stableSlashed);
        }
        // Burn slashed SEW tokens (deflationary)
        // Transfer to slashing module first, then it burns
        if (sewSlashed > 0) {
            if (slashingModule == address(0)) revert ZeroAddress('slashingModule');
            sewToken.safeTransfer(slashingModule, sewSlashed);
        }

        emit BondSlashed(resolver, stableSlashed, sewSlashed, amount);
    }

    /**
     * @notice Slash senior's coverage (called by slashing module)
     * @param senior Address of senior to slash
     * @param amount Amount to slash (in USD, 18 decimals)
     * @param slashedFor Address of junior this slash is for
     * @return stableSlashed Amount of stable slashed
     * @return sewSlashed Amount of SEW slashed
     */
    function slashCoverage(
        address senior,
        uint256 amount,
        address slashedFor
    ) external onlyRole(ROLE_SLASHING_MODULE) returns (uint256 stableSlashed, uint256 sewSlashed) {
        BondComposition storage bond = resolverBonds[senior];

        uint256 freeStake = bond.effectiveBondUSD > totalLockedStake[senior]
            ? bond.effectiveBondUSD - totalLockedStake[senior]
            : 0;
        if (amount > freeStake) amount = freeStake;

        // Clamp amount to available bond (prevents underflow after multiple slashes)
        if (amount > bond.effectiveBondUSD) {
            amount = bond.effectiveBondUSD;
        }
        if (bond.effectiveBondUSD == 0 || amount == 0) {
            revert InsufficientBond(senior, bond.effectiveBondUSD, amount);
        }

        // Calculate proportional slash (same as slash())
        uint256 totalBond = bond.effectiveBondUSD;

        if (totalBond > 0) {
            uint256 stableValueUSD = BondValuationLibrary.calculateEffectiveBondUSD(
                bond.stableAmount,
                0,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );

            if (stableValueUSD > 0 && bond.stableAmount > 0) {
                stableSlashed = (bond.stableAmount * amount) / totalBond;
                if (stableSlashed > bond.stableAmount) stableSlashed = bond.stableAmount;
            }

            if (bond.sewAmount > 0) {
                uint256 sewValueUSD = totalBond - stableValueUSD;
                if (sewValueUSD > 0) {
                    sewSlashed = (bond.sewAmount * amount) / totalBond;
                    if (sewSlashed > bond.sewAmount) sewSlashed = bond.sewAmount;
                }
            }
        }

        // Update bond
        bond.stableAmount -= stableSlashed;
        bond.sewAmount -= sewSlashed;

        // Recalculate effectiveBondUSD from remaining amounts (ensures consistency)
        if (bond.stableAmount > 0 || bond.sewAmount > 0) {
            bond.effectiveBondUSD = BondValuationLibrary.calculateEffectiveBondUSD(
                bond.stableAmount,
                bond.sewAmount,
                PRECISION,
                SEW_HAIRCUT_BPS,
                STABLE_DECIMALS,
                SEW_DECIMALS
            );
        } else {
            bond.effectiveBondUSD = 0;
        }

        bond.lastUpdated = block.timestamp;

        // Also reduce reserved coverage if this senior was providing coverage
        if (reservedCoverage[senior] > 0) {
            uint256 coverageReduction = amount;
            if (coverageReduction > reservedCoverage[senior]) {
                coverageReduction = reservedCoverage[senior];
            }
            reservedCoverage[senior] -= coverageReduction;
        }

        // Transfer slashed stable to slashing module
        if (stableSlashed > 0) {
            if (slashingModule == address(0)) revert ZeroAddress('slashingModule');
            stableToken.safeTransfer(slashingModule, stableSlashed);
        }
        // Transfer slashed SEW tokens to slashing module (for burning)
        if (sewSlashed > 0) {
            if (slashingModule == address(0)) revert ZeroAddress('slashingModule');
            sewToken.safeTransfer(slashingModule, sewSlashed);
        }

        emit CoverageSlashed(senior, amount, slashedFor);
        emit BondSlashed(senior, stableSlashed, sewSlashed, amount);
    }

    /**
     * @notice Record a USD-denominated vindication liability without minting stake.
     * @dev The receivable is intentionally excluded from bonded balances and capacity.
     *      A future funded recovery path must transfer real assets before adding stake.
     */
    function recordVindicationReceivable(address resolver, uint256 amountUSD) external onlyRole(ROLE_SLASHING_MODULE) {
        if (resolver == address(0)) revert ZeroAddress('resolver');
        if (amountUSD == 0) return;
        uint256 total = vindicationReceivableUSD[resolver] + amountUSD;
        vindicationReceivableUSD[resolver] = total;
        emit VindicationReceivableRecorded(resolver, amountUSD, total);
    }

    /**
     * @notice Check if resolver is frozen (by slashing module)
     * @param resolver Address to check
     * @return frozen True if frozen
     */
    function isResolverFrozen(address resolver) public view returns (bool frozen) {
        if (slashingModule == address(0)) return false;

        // Call slashing module to check freeze status
        (bool success, bytes memory data) = slashingModule.staticcall(
            abi.encodeWithSignature('isResolverFrozen(address)', resolver)
        );

        if (success && data.length >= 32) {
            frozen = abi.decode(data, (bool));
        }
    }

    // ============ Admin Functions ============

    /**
     * @notice Set minimum stake for tier
     */
    function setMinimumStake(uint8 tier, uint256 minimum) external onlyRole(ROLE_TIMELOCK) {
        uint256 oldMinimum = minimumStakes[tier];
        minimumStakes[tier] = minimum;
        emit MinimumStakeUpdated(tier, oldMinimum, minimum);
    }

    /**
     * @notice Set unstake period (not used in this version, delays are constants)
     */
    function setUnstakePeriod(uint256 period) external onlyRole(ROLE_TIMELOCK) {
        // No-op: Delays are constants in this version
        emit UnstakePeriodUpdated(0, period);
    }

    /**
     * @notice Pause staking
     */
    function pause(string memory reason) external onlyRole(ROLE_TIMELOCK) {
        paused = true;
        emit EmergencyPaused(_msgSender(), reason);
    }

    /**
     * @notice Unpause staking
     */
    function unpause() external onlyRole(ROLE_TIMELOCK) {
        paused = false;
        emit EmergencyUnpaused(_msgSender());
    }

    /**
     * @notice Set resolver tier (0 = resolver, 1 = senior)
     */
    function setResolverTier(address resolver, uint8 tier) external onlyRole(ROLE_TIMELOCK) {
        if (tier > 1) revert InvalidTier(tier, 1);
        uint8 oldTier = resolverTier[resolver];
        resolverTier[resolver] = tier;
        emit TierUpdated(resolver, oldTier, tier);
    }

    /**
     * @notice Set resolution module address
     */
    function setResolutionModule(address module) external onlyRole(ROLE_TIMELOCK) {
        if (module == address(0)) revert ZeroModuleAddress();
        if (activeResolutionAssignments != 0) revert ActiveResolutionAssignments(activeResolutionAssignments);
        address oldModule = resolutionModule;
        if (oldModule == module) return;
        if (oldModule != address(0)) _revokeRole(ROLE_RESOLUTION_MODULE, oldModule);
        _grantRole(ROLE_RESOLUTION_MODULE, module);
        resolutionModule = module;
    }

    /**
     * @notice Set slashing module address
     */
    function setSlashingModule(address module) external onlyRole(ROLE_TIMELOCK) {
        if (module == address(0)) revert ZeroModuleAddress();
        address oldModule = slashingModule;
        if (oldModule == module) return;
        if (oldModule != address(0)) {
            (bool ok, bytes memory result) = oldModule.staticcall(abi.encodeWithSignature("totalPendingSlashCount()"));
            if (!ok || result.length != 32) revert PendingSlashingOperations(type(uint256).max);
            uint256 pending = abi.decode(result, (uint256));
            if (pending != 0) revert PendingSlashingOperations(pending);
            _revokeRole(ROLE_SLASHING_MODULE, oldModule);
        }
        slashingModule = module;
        _grantRole(ROLE_SLASHING_MODULE, module);
    }

    /// @notice Revoke a stale resolution-module role after active assignments are reconciled.
    function revokeStaleResolutionModule(address module) external onlyRole(ROLE_TIMELOCK) {
        if (activeResolutionAssignments != 0) revert ActiveResolutionAssignments(activeResolutionAssignments);
        if (module == resolutionModule) revert ZeroModuleAddress();
        _revokeRole(ROLE_RESOLUTION_MODULE, module);
    }

    /// @notice Revoke a stale slashing-module role after its pending operations are cleared.
    function revokeStaleSlashingModule(address module) external onlyRole(ROLE_TIMELOCK) {
        (bool ok, bytes memory result) = module.staticcall(abi.encodeWithSignature("totalPendingSlashCount()"));
        if (!ok || result.length != 32) revert PendingSlashingOperations(type(uint256).max);
        uint256 pending = abi.decode(result, (uint256));
        if (pending != 0) revert PendingSlashingOperations(pending);
        if (module == slashingModule) revert ZeroModuleAddress();
        _revokeRole(ROLE_SLASHING_MODULE, module);
    }
}
