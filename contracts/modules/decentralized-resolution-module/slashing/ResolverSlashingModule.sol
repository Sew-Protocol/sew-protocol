// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import '../interfaces/ISlashingModule.sol';
import '../staking/ResolverStakingModule.sol';
import '../InsurancePoolVault.sol';
import '@openzeppelin/contracts/access/AccessControl.sol';
import '@openzeppelin/contracts/utils/ReentrancyGuard.sol';
import '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';

/**
 * @title ResolverSlashingModule
 * @notice Real slashing implementation for DR v3 with conservative penalties
 * @dev Key Features:
 *      - Trigger types: missed accept, missed resolve, unresponsive
 *      - No reversal slashing initially (too harsh for early rollout)
 *      - Conservative penalty schedule: 2% (accept), 5% (resolve), 10% (unresponsive)
 *      - Waterfall: Resolver bond first, then senior coverage after exhaustion
 *      - Circuit breakers: Mass unavailability detection → throttle assignments
 *
 * Security Properties:
 *      1. Slashes never exceed caps (per-slash and per-period)
 *      2. No double slashing (one slash per offense)
 *      3. Freeze logic prevents withdrawal during slash processing
 *      4. Waterfall ordering: junior exhausted before senior exposed
 */
contract ResolverSlashingModule is ISlashingModule, AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ Custom Errors ============
    error ZeroAddress(string field);
    error AlreadySlashedForWorkflow(address escrowContract, uint256 workflowId, address resolver);
    error SlashNotPending(uint256 slashId, SlashStatus currentStatus);
    error AppealWindowOpen(uint256 slashId, uint256 appealDeadline, uint256 currentTime);
    error AppealWindowClosed(uint256 slashId, uint256 appealDeadline, uint256 currentTime);
    error NotResolver(address caller, address expectedResolver);
    error AlreadyAppealed(uint256 slashId);
    error AppealAlreadyResolved(uint256 appealId);
    error FraudSlashingNotEnabled();
    error InvalidBps(uint256 bps, uint256 maxBps);
    error ReversalSlashingRequiresFundedRedemption();
    error CooldownNotPassed(uint256 availableAt, uint256 currentTime);
    error ZeroAmount();
    error SlashNotFound(uint256 slashId);
    error ReversalSlashIdentityMismatch(uint256 slashId, address expectedEscrow, address actualEscrow, uint256 expectedWorkflow, uint256 actualWorkflow);
    error SlashAppealUnresolved(uint256 slashId);
    error AppealResolutionWindowOpen(uint256 slashId, uint256 deadline, uint256 currentTime);
    error AppealResolutionWindowExpired(uint256 slashId, uint256 deadline, uint256 currentTime);

    // ============ Constants ============

    bytes32 public constant ROLE_TIMELOCK = keccak256('ROLE_TIMELOCK');
    bytes32 public constant ROLE_RESOLUTION_MODULE = keccak256('ROLE_RESOLUTION_MODULE');

    uint256 public constant BASIS_POINTS = 10000;
    uint256 public constant PRECISION = 1e18;

    // v3 objective slashing schedule (basis points)
    uint256 public constant PENALTY_MISSED_ACCEPT = 25; // 0.25% (25 bps)
    uint256 public constant PENALTY_MISSED_RESOLVE = 200; // 2% (200 bps)
    uint256 public constant PENALTY_REPEAT_RESOLVE = 500; // 5% (500 bps) - repeat missed resolve in same epoch
    uint256 public constant PENALTY_REVERSAL = 0; // Disabled until funded vindication redemption exists.

    // Epoch-based slash caps (v3)
    uint256 public constant EPOCH_LENGTH = 7 days;
    uint256 public constant RESOLVER_SLASH_CAP_BPS = 2000; // 20% per resolver per epoch
    uint256 public constant SENIOR_SLASH_CAP_BPS = 1000; // 10% per senior per epoch

    // Legacy slash caps (kept for backward compatibility)
    uint256 public constant MAX_SLASH_PER_OFFENSE = 5000; // 50% max per slash
    uint256 public constant MAX_SLASH_PER_PERIOD = 10000; // 100% max per 30 days
    uint256 public constant SLASH_PERIOD = 30 days;

    // Circuit breaker thresholds
    uint256 public constant MASS_UNAVAILABILITY_THRESHOLD = 3000; // 30% of resolvers
    uint256 public constant CIRCUIT_BREAKER_COOLDOWN = 1 hours;

    // Contest window for TIMEOUT_RESOLVE automated slashes.
    // Resolver may call appealSlash() within this window (requires appeal bond).
    // If no appeal is filed, executeSlash() becomes callable by ROLE_RESOLUTION_MODULE.
    uint256 public constant TIMEOUT_RESOLVE_CONTEST_WINDOW = 24 hours;

    // SEW burn handling:
    // Prefer reducing totalSupply via ERC20Burnable.burn(uint256) if the token supports it.
    // Fallback is a transfer to a well-known dead address (effective burn, but supply not reduced).
    address public constant DEAD_BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    // ============ State Variables ============

    ResolverStakingModule public stakingModule;
    InsurancePoolVault public insurancePoolVault;
    IERC20 public stableToken;

    bool public circuitBreakerActive;
    uint256 public lastCircuitBreakerTrigger;

    // Slash tracking
    uint256 private _nextSlashId;
    mapping(uint256 => SlashEvent) public slashEvents; // slashId => SlashEvent
    mapping(uint256 => SlashAppeal) public slashAppeals; // slashId => SlashAppeal

    // Prevent double slashing
    mapping(address => mapping(uint256 => mapping(address => bool))) public workflowSlashed; // escrowContract => workflowId => resolver => slashed

    // Per-resolver slash tracking (for caps)
    struct SlashPeriodTracker {
        uint256 periodStart;
        uint256 totalSlashedInPeriod;
    }
    mapping(address => SlashPeriodTracker) public slashTrackers;

    // v3 epoch-based slash tracking
    struct EpochSlashTracker {
        uint256 epochStart;
        uint256 totalSlashedInEpoch;
        uint256 lastSlashTime;
        uint8 slashCount; // Count of slashes in this epoch
    }
    mapping(address => EpochSlashTracker) public epochSlashTrackers;

    // Freeze tracking (prevents withdrawal during slash processing)
    mapping(address => uint256) public frozenUntil; // resolver => timestamp
    mapping(address => uint256) public freezeUntil; // resolver => timestamp (for insufficient bond)

    // Reversal slash by fully scoped workflow identity: escrow => workflow => round => slashId.
    mapping(address => mapping(uint256 => mapping(uint8 => uint256))) public reversalSlashByRound;

    // Appeal bond custody: slashId => amount held in this contract pending resolveAppeal.
    // Non-zero only while a PENDING slash has an active (unresolved) appeal.
    mapping(uint256 => uint256) public appealBondsHeld;
    
    // v3 freeze durations
    uint256 public constant FREEZE_DURATION_SEVERE = 72 hours; // Severe event (missed resolve deadline)
    uint256 public constant FREEZE_DURATION_REPEATED = 7 days; // Repeated severe event within epoch
    uint256 public constant FREEZE_DURATION_LEGACY = 7 days; // Legacy freeze duration (backward compatibility)

    // Mass unavailability tracking
    struct UnavailabilityStats {
        uint256 totalResolvers;
        uint256 unavailableCount;
        uint256 lastUpdate;
    }
    UnavailabilityStats public unavailabilityStats;
    mapping(address => bool) public resolverUnavailable;

    // Slash config (governance-controlled)
    SlashConfig public slashConfig;

    // Efficient pending slash tracking
    mapping(address => uint256) public pendingSlashCount;
    uint256 public totalPendingSlashCount;
    mapping(address => uint256) public juniorsPendingSlashCount;

    // Explicit accounting for slashed funds retained in this module.
    // This tracks the currently unallocated stable amount from distribution policy.
    uint256 public retainedSlashReserves;
    // Protocol's 30% share is held here as a funded, withdrawable liability.
    uint256 public protocolSlashReserves;

    // ============ Events ============

    event SlashExecutedWithWaterfall(
        uint256 indexed slashId,
        address indexed resolver,
        address indexed senior,
        uint256 resolverSlashed,
        uint256 seniorSlashed,
        uint256 totalSlashed
    );
    event ResolverFrozen(address indexed resolver, uint256 frozenUntil);
    event ResolverUnfrozen(address indexed resolver);
    event MassUnavailabilityDetected(
        uint256 unavailableCount,
        uint256 totalResolvers,
        uint256 percentage
    );
    event CircuitBreakerActivated(string reason);
    event CircuitBreakerDeactivated();
    event SlashCapEnforced(
        address indexed resolver,
        uint256 requestedSlash,
        uint256 actualSlash,
        string reason
    );

    event SlashedSEWHandled(uint256 indexed workflowId, uint256 amount, bool supplyReduced);
    event SlashReservesUpdated(uint256 addedAmount, uint256 newTotal, uint256 indexed workflowId);
    event ProtocolSlashReserveUpdated(uint256 addedAmount, uint256 newTotal, uint256 indexed workflowId);
    event ProtocolSlashReserveWithdrawn(address indexed recipient, uint256 amount, uint256 remaining);
    error ProtocolSlashReserveExceeded(uint256 requested, uint256 available);
    event UnavailabilityStatsUpdated(uint256 totalResolvers, uint256 unavailableCount, uint256 lastUpdate);

    // ============ Initialization ============

    constructor(
        address initialOwner,
        address _stakingModule,
        address _insurancePoolVault,
        address _stableToken
    ) {
        if (_stakingModule == address(0)) revert ZeroAddress('stakingModule');
        if (_insurancePoolVault == address(0)) revert ZeroAddress('insurancePoolVault');
        if (_stableToken == address(0)) revert ZeroAddress('stableToken');

        // OpenZeppelin best practice: Grant DEFAULT_ADMIN_ROLE to deployer
        // Deployment scripts will transfer this to TimelockController
        _grantRole(DEFAULT_ADMIN_ROLE, initialOwner);

        stakingModule = ResolverStakingModule(_stakingModule);
        insurancePoolVault = InsurancePoolVault(_insurancePoolVault);
        stableToken = IERC20(_stableToken);

        // Note: ROLE_SLASHING_MODULE must be granted by vault admin after initialization
        // This is done in test setup and deployment scripts

        _nextSlashId = 1;
        circuitBreakerActive = false;

        // Initialize slash config with conservative defaults
        slashConfig = SlashConfig({
            timeoutSlashBps: PENALTY_MISSED_RESOLVE, // 200 bps (2%)
            reversalSlashBps: PENALTY_REVERSAL, // 0 bps initially (disabled)
            fraudSlashBps: 0, // Not implemented yet
            maxSlashPerPeriod: MAX_SLASH_PER_PERIOD,
            slashPeriod: SLASH_PERIOD,
            appealWindow: 3 days,
            appealBond: 100e18, // 100 USD
            appealResolutionTimeout: 7 days
        });
    }

    // ============ Core Slashing Functions ============

    /**
     * @notice Propose a slash (not used in automated flow, for manual slashes)
     */
    function proposeSlash(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        SlashReason reason,
        bytes calldata evidence
    ) external override onlyRole(ROLE_TIMELOCK) returns (uint256 slashId) {
        if (workflowSlashed[escrowContract][workflowId][resolver]) {
            revert AlreadySlashedForWorkflow(escrowContract, workflowId, resolver);
        }

        slashId = _nextSlashId++;

        uint256 slashAmount = _calculateSlashAmount(resolver, reason);

        slashEvents[slashId] = SlashEvent({
            slashId: slashId,
            workflowId: workflowId,
            escrowContract: escrowContract,
            resolver: resolver,
            reason: reason,
            amount: slashAmount,
            proposedAt: block.timestamp,
            executedAt: 0,
            appealDeadline: block.timestamp + slashConfig.appealWindow,
            status: SlashStatus.PENDING,
            proposer: _msgSender(),
            evidence: evidence
        });

        emit SlashProposed(slashId, workflowId, resolver, reason, slashAmount, _msgSender());
        _recordPendingSlash(resolver);
        return slashId;
    }

    /**
     * @notice Execute a slash (with waterfall: resolver → senior)
     * @dev Callable by ROLE_TIMELOCK (manual / fraud slashes) or ROLE_RESOLUTION_MODULE
     *      (automated timeout slashes after the contest window has expired).
     */
    function executeSlash(uint256 slashId) external override nonReentrant {
        require(
            hasRole(ROLE_TIMELOCK, _msgSender()) || hasRole(ROLE_RESOLUTION_MODULE, _msgSender()),
            'Not authorized'
        );
        SlashEvent storage slashEvent = slashEvents[slashId];
        if (slashEvent.slashId == 0) revert SlashNotFound(slashId);

        if (slashEvent.status != SlashStatus.PENDING) revert SlashNotPending(slashId, slashEvent.status);
        if (block.timestamp <= slashEvent.appealDeadline) {
            revert AppealWindowOpen(slashId, slashEvent.appealDeadline, block.timestamp);
        }
        SlashAppeal storage appeal = slashAppeals[slashId];
        if (appeal.slashId != 0 && !appeal.resolved) revert SlashAppealUnresolved(slashId);

        address resolver = slashEvent.resolver;
        uint256 slashAmount = slashEvent.amount;

        // Reset tracking before slash
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        // Execute waterfall slash
        (uint256 resolverSlashed, uint256 seniorSlashed, address senior) = _executeWaterfallSlash(
            resolver,
            slashAmount,
            slashEvent.escrowContract,
            slashEvent.workflowId
        );

        uint256 totalSlashed = resolverSlashed + seniorSlashed;

        // Update slash event
        slashEvent.status = SlashStatus.EXECUTED;
        slashEvent.executedAt = block.timestamp;
        
        _clearPendingSlash(resolver);

        // Mark as slashed
        workflowSlashed[slashEvent.escrowContract][slashEvent.workflowId][resolver] = true;

        // Freeze resolver
        _freezeResolver(resolver);

        // Distribute slashed funds (using actual token amounts received)
        SlashDistribution memory distribution = _distributeSlashedFunds(
            _currentSlashStableAmount,
            slashEvent.reason,
            slashEvent.workflowId
        );

        // Reset tracking after distribution
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        emit SlashExecuted(slashId, resolver, totalSlashed, distribution);
        emit SlashExecutedWithWaterfall(
            slashId,
            resolver,
            senior,
            resolverSlashed,
            seniorSlashed,
            totalSlashed
        );
    }

    /**
     * @notice Appeal a PENDING slash within the appeal/contest window.
     * @dev If slashConfig.appealBond > 0 the caller must have approved this contract to
     *      spend that amount of stableToken beforehand. The bond is held until resolveAppeal.
     */
    function appealSlash(
        uint256 slashId,
        string calldata reason,
        bytes calldata evidence
    ) external override nonReentrant {
        SlashEvent storage slashEvent = slashEvents[slashId];
        if (slashEvent.slashId == 0) revert SlashNotFound(slashId);

        if (slashEvent.status != SlashStatus.PENDING) revert SlashNotPending(slashId, slashEvent.status);
        if (block.timestamp > slashEvent.appealDeadline) {
            revert AppealWindowClosed(slashId, slashEvent.appealDeadline, block.timestamp);
        }
        if (_msgSender() != slashEvent.resolver) revert NotResolver(_msgSender(), slashEvent.resolver);
        // Disallow duplicate appeals for the same slashId (pending or resolved).
        // Prevents appeal metadata overwrite and bond custody/accounting inconsistencies.
        if (slashAppeals[slashId].slashId != 0) {
            revert AlreadyAppealed(slashId);
        }

        // Collect appeal bond before recording the appeal (checks-effects-interactions).
        uint256 bondAmount = slashConfig.appealBond;
        if (bondAmount > 0) {
            stableToken.safeTransferFrom(_msgSender(), address(this), bondAmount);
            appealBondsHeld[slashId] = bondAmount;
        }

        // Record appeal
        slashAppeals[slashId] = SlashAppeal({
            slashId: slashId,
            appellant: _msgSender(),
            appealBond: bondAmount,
            appealedAt: block.timestamp,
            resolutionDeadline: block.timestamp + slashConfig.appealResolutionTimeout,
            reason: reason,
            evidence: evidence,
            resolved: false,
            upheld: false
        });

        emit SlashAppealed(slashId, _msgSender(), bondAmount, reason);
    }

    /**
     * @notice Resolve an appeal
     * @dev Reverts with CannotReverseExecutedSlash if the slash has already been executed.
     *      If upheld: cancels the slash (status→REVERSED) and refunds the appeal bond.
     *      If not upheld: slash remains PENDING (executeSlash is callable after appeal window)
     *      and the appeal bond is forfeited to the insurance pool.
     */
    function resolveAppeal(uint256 slashId, bool upheld) external override onlyRole(ROLE_TIMELOCK) {
        SlashAppeal storage appeal = slashAppeals[slashId];
        SlashEvent storage slashEvent = slashEvents[slashId];
        if (slashEvent.slashId == 0) revert SlashNotFound(slashId);

        // Guard: funds already distributed for executed slashes; reversal would require minting.
        if (slashEvent.status == SlashStatus.EXECUTED) revert CannotReverseExecutedSlash(slashId);

        if (appeal.resolved) revert AppealAlreadyResolved(slashId);
        if (slashEvent.status != SlashStatus.PENDING) revert SlashNotPending(slashId, slashEvent.status);
        if (block.timestamp > appeal.resolutionDeadline) {
            revert AppealResolutionWindowExpired(slashId, appeal.resolutionDeadline, block.timestamp);
        }

        appeal.resolved = true;
        appeal.upheld = upheld;

        uint256 bondHeld = appealBondsHeld[slashId];
        // Clear bond custody regardless of outcome.
        if (bondHeld > 0) {
            appealBondsHeld[slashId] = 0;
        }

        if (!upheld) {
            // Appeal rejected — slash proceeds. Forfeit bond to insurance pool.
            if (bondHeld > 0) {
                stableToken.safeTransfer(address(insurancePoolVault), bondHeld);
                insurancePoolVault.recordDeposit(bondHeld, SlashReason.FRAUD, slashEvent.workflowId, address(0));
            }
            emit SlashAppealResolved(slashId, false, address(0), 0);
        } else {
            // Appeal accepted — cancel slash. Refund bond to resolver.
            slashEvent.status = SlashStatus.REVERSED;
            _clearPendingSlash(slashEvent.resolver);
            if (bondHeld > 0) {
                stableToken.safeTransfer(appeal.appellant, bondHeld);
            }
            emit SlashReversed(slashId, slashEvent.resolver, slashEvent.amount);
            emit SlashAppealResolved(slashId, true, slashEvent.resolver, bondHeld);
        }
    }

    /**
     * @notice Resolve an undecided appeal in the resolver's favor after its fixed deadline.
     * @dev This prevents an accepted appeal from immobilizing resolver capital indefinitely.
     *      Expiry cancels the slash and returns the appeal bond; no slash execution is possible.
     */
    function expireSlashAppeal(uint256 slashId) external override nonReentrant {
        SlashAppeal storage appeal = slashAppeals[slashId];
        SlashEvent storage slashEvent = slashEvents[slashId];
        if (slashEvent.slashId == 0) revert SlashNotFound(slashId);
        if (appeal.slashId == 0) revert SlashNotFound(slashId);
        if (appeal.resolved) revert AppealAlreadyResolved(slashId);
        if (slashEvent.status != SlashStatus.PENDING) revert SlashNotPending(slashId, slashEvent.status);
        if (block.timestamp <= appeal.resolutionDeadline) {
            revert AppealResolutionWindowOpen(slashId, appeal.resolutionDeadline, block.timestamp);
        }

        appeal.resolved = true;
        appeal.upheld = true;
        slashEvent.status = SlashStatus.REVERSED;
        _clearPendingSlash(slashEvent.resolver);

        uint256 bondHeld = appealBondsHeld[slashId];
        if (bondHeld > 0) {
            appealBondsHeld[slashId] = 0;
            stableToken.safeTransfer(appeal.appellant, bondHeld);
        }

        emit SlashReversed(slashId, slashEvent.resolver, slashEvent.amount);
        emit SlashAppealResolved(slashId, true, slashEvent.resolver, bondHeld);
        emit SlashAppealExpiredInResolverFavor(slashId, slashEvent.resolver, bondHeld);
    }

    // ============ Automated Slashing (Called by Resolution Module) ============

    /**
     * @notice Slash for timeout (missed accept or missed resolve)
     * @param workflowId Dispute ID
     * @param escrowContract Related escrow contract
     * @param resolver Resolver who timed out
     * @param timeoutType 0 = accept (TIMEOUT_ACCEPT, immediate), 1 = resolve (TIMEOUT_RESOLVE, 24h contest window)
     */
    function slashForTimeout(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        uint8 timeoutType
    ) external override onlyRole(ROLE_RESOLUTION_MODULE) returns (uint256 slashId) {
        // Reset tracking before slash
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        // Check if already slashed for this workflow
        if (workflowSlashed[escrowContract][workflowId][resolver]) {
            return 0; // Already slashed, skip
        }

        // Check circuit breaker
        if (circuitBreakerActive) {
            emit SlashCapEnforced(resolver, 0, 0, 'Circuit breaker active');
            return 0;
        }

        // Determine slash reason and amount
        SlashReason reason = (timeoutType == 0)
            ? SlashReason.TIMEOUT_ACCEPT
            : SlashReason.TIMEOUT_RESOLVE;

        uint256 slashAmount = _calculateSlashAmount(resolver, reason);

        // Check if slash would exceed caps
        slashAmount = _enforceSlashCaps(resolver, slashAmount);

        if (slashAmount == 0) {
            return 0; // Cap reached, skip slash
        }

        slashId = _nextSlashId++;

        if (reason == SlashReason.TIMEOUT_ACCEPT) {
            // Low-penalty, highly objective offense — execute immediately.
            slashEvents[slashId] = SlashEvent({
                slashId: slashId,
                workflowId: workflowId,
                escrowContract: escrowContract,
                resolver: resolver,
                reason: reason,
                amount: slashAmount,
                proposedAt: block.timestamp,
                executedAt: block.timestamp,
                appealDeadline: 0,
                status: SlashStatus.EXECUTED,
                proposer: _msgSender(),
                evidence: ''
            });

            // Execute waterfall slash immediately
            (uint256 resolverSlashed, uint256 seniorSlashed, address senior) = _executeWaterfallSlash(
                resolver,
                slashAmount,
                escrowContract,
                workflowId
            );

            uint256 totalSlashed = resolverSlashed + seniorSlashed;

            // Mark as slashed
            workflowSlashed[escrowContract][workflowId][resolver] = true;

            // Freeze resolver
            _freezeResolver(resolver);

            // Distribute slashed funds
            SlashDistribution memory distribution = _distributeSlashedFunds(
                _currentSlashStableAmount,
                reason,
                workflowId
            );

            _currentSlashStableAmount = 0;
            _currentSlashSewAmount = 0;

            _updateUnavailabilityStats(resolver, true);

            emit SlashProposed(slashId, workflowId, resolver, reason, slashAmount, _msgSender());
            emit SlashExecuted(slashId, resolver, totalSlashed, distribution);
            emit SlashExecutedWithWaterfall(slashId, resolver, senior, resolverSlashed, seniorSlashed, totalSlashed);
        } else {
            // TIMEOUT_RESOLVE: higher penalty — give resolver a 24h contest window.
            // The resolver may call appealSlash() (posting the appeal bond) within the window.
            // If no appeal is filed, ROLE_RESOLUTION_MODULE calls executeSlash() after the deadline.
            slashEvents[slashId] = SlashEvent({
                slashId: slashId,
                workflowId: workflowId,
                escrowContract: escrowContract,
                resolver: resolver,
                reason: reason,
                amount: slashAmount,
                proposedAt: block.timestamp,
                executedAt: 0,
                appealDeadline: block.timestamp + TIMEOUT_RESOLVE_CONTEST_WINDOW,
                status: SlashStatus.PENDING,
                proposer: _msgSender(),
                evidence: ''
            });

            // Mark as slashed immediately so the same workflow cannot be double-slashed
            // while the contest window is open.
            workflowSlashed[escrowContract][workflowId][resolver] = true;

            // Freeze resolver now to lock stake during the contest window.
            // Waterfall execution is deferred until executeSlash().
            _freezeResolver(resolver);

            emit SlashProposed(slashId, workflowId, resolver, reason, slashAmount, _msgSender());
            _recordPendingSlash(resolver);
        }

        return slashId;
    }

    /**
     * @notice Slash for reversal
     */
    function slashForReversal(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        uint8 priorRound
    ) external override onlyRole(ROLE_RESOLUTION_MODULE) returns (uint256 slashId) {
        priorRound;
        // Reversal slashing is an optional DR v3 policy. Zero is a sentinel meaning
        // no slash record was created; callers must not treat it as slash evidence.
        // Dispute finality and appeal-bond disposition are separate and must not be
        // blocked by a disabled penalty.
        if (slashConfig.reversalSlashBps == 0) return 0;

        // Reset tracking before slash
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        // Check if already slashed for this workflow
        if (workflowSlashed[escrowContract][workflowId][resolver]) {
            return 0; // Already slashed, skip
        }

        // Check circuit breaker
        if (circuitBreakerActive) {
            emit SlashCapEnforced(resolver, 0, 0, 'Circuit breaker active');
            return 0;
        }

        // Determine slash reason and amount
        SlashReason reason = SlashReason.REVERSAL;
        uint256 slashAmount = _calculateSlashAmount(resolver, reason);

        // Check if slash would exceed caps
        slashAmount = _enforceSlashCaps(resolver, slashAmount);

        if (slashAmount == 0) {
            return 0; // Cap reached, skip slash
        }

        // Create slash event
        slashId = _nextSlashId++;

        slashEvents[slashId] = SlashEvent({
            slashId: slashId,
            workflowId: workflowId,
            escrowContract: escrowContract,
            resolver: resolver,
            reason: reason,
            amount: slashAmount,
            proposedAt: block.timestamp,
            executedAt: block.timestamp, // Auto-execute
            appealDeadline: 0, // No appeal for automated slashes
            status: SlashStatus.EXECUTED,
            proposer: _msgSender(),
            evidence: ''
        });

        // Execute waterfall slash immediately
        (uint256 resolverSlashed, uint256 seniorSlashed, address senior) = _executeWaterfallSlash(
            resolver,
            slashAmount,
            escrowContract,
            workflowId
        );

        uint256 totalSlashed = resolverSlashed + seniorSlashed;
        // Vindication restores only the amount the waterfall actually removed.
        // The configured slash can exceed the unlocked resolver stake and any
        // available senior coverage, so it is not a realized liability until
        // the waterfall completes.
        slashEvents[slashId].amount = totalSlashed;

        // Track reversal slash by round for vindication checks
        reversalSlashByRound[escrowContract][workflowId][priorRound] = slashId;

        // Mark as slashed
        workflowSlashed[escrowContract][workflowId][resolver] = true;

        // Freeze resolver
        _freezeResolver(resolver);

        // Distribute slashed funds
        SlashDistribution memory distribution = _distributeSlashedFunds(
            _currentSlashStableAmount,
            reason,
            workflowId
        );

        // Reset tracking after distribution
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        emit SlashProposed(slashId, workflowId, resolver, reason, slashAmount, _msgSender());
        emit SlashExecuted(slashId, resolver, totalSlashed, distribution);
        emit SlashExecutedWithWaterfall(
            slashId,
            resolver,
            senior,
            resolverSlashed,
            seniorSlashed,
            totalSlashed
        );
        return slashId;
    }

    /**
     * @notice Restore reversal slashes when a higher-level resolution vindicates a prior resolver.
     * @dev Iterates prior rounds and credits resolver stake for reversals that are now vindicated.
     *      Only affects Track 1 reversal slashes (status=EXECUTED, reason=REVERSAL, appealDeadline=0).
     *      The slashed funds have already been distributed — this crediting represents a
     *      protocol-backed liability restoration rather than a fund clawback.
     * @param workflowId Escrow transfer ID (escrowId) for the disputed escrow
     * @param currentIsRelease Whether the current resolution outcome is release (true) or cancel (false)
     * @param priorDecisions Array of ResolutionOutcome for each prior round (indexed by round)
     * @return restoredCount Number of slashes restored
     */
    function restoreReversalSlashOnVindication(
        uint256 workflowId,
        address escrowContract,
        bool currentIsRelease,
        uint8[] calldata priorDecisions
    ) external override onlyRole(ROLE_RESOLUTION_MODULE) returns (uint256 restoredCount) {
        restoredCount = 0;

        for (uint8 round = 0; round < priorDecisions.length; round++) {
            uint256 slashId = reversalSlashByRound[escrowContract][workflowId][round];
            if (slashId == 0) continue;

            SlashEvent storage slashEvent = slashEvents[slashId];
            if (slashEvent.escrowContract != escrowContract || slashEvent.workflowId != workflowId) {
                revert ReversalSlashIdentityMismatch(
                    slashId,
                    escrowContract,
                    slashEvent.escrowContract,
                    workflowId,
                    slashEvent.workflowId
                );
            }

            // Only Track 1 automated reversal slashes (immediately executed, no appeal window)
            if (
                slashEvent.status != SlashStatus.EXECUTED ||
                slashEvent.reason != SlashReason.REVERSAL
            ) continue;

            // Read prior round's decision and check if it was reversed
            // priorDecisions[round] is the decision at this round
            // A prior round was reversed if its decision differs from the next round's decision
            uint8 priorDecision = priorDecisions[round];
            if (priorDecisions.length <= round + 1) continue; // No next round to compare
            uint8 nextDecision = priorDecisions[round + 1];

            // Check if the prior round's decision was actually reversed (next round differs)
            if (priorDecision == nextDecision) continue;

            // Check vindication: does the current outcome agree with the prior decision?
            // priorDecision maps: 0=NONE, 1=RELEASE, 2=CANCEL
            // currentIsRelease: true=RELEASE, false=CANCEL
            bool vindicated;
            if (currentIsRelease) {
                vindicated = (priorDecision == 1); // RELEASE
            } else {
                vindicated = (priorDecision == 2); // CANCEL
            }

            if (!vindicated) continue;

            // Restore resolver's stake (protocol-backed credit, no token clawback)
            uint256 restoreAmount = slashEvent.amount;
            if (restoreAmount == 0) continue;

            // Credit resolver's stake via staking module
            if (address(stakingModule) != address(0)) {
                stakingModule.recordVindicationReceivable(slashEvent.resolver, restoreAmount);
            }

            // Mark slash as reversed-with-credit
            slashEvent.status = SlashStatus.REVERSED_WITH_CREDIT;

            emit SlashRestoredOnVindication(
                slashId,
                slashEvent.resolver,
                restoreAmount,
                round,
                block.timestamp
            );
            restoredCount++;
        }
    }

    /**
     * @notice Slash for fraud (provable malicious behavior)
     * @dev Creates a PENDING slash so the resolver can exercise their right to appeal.
     *      Execution is deferred: call executeSlash() after the appeal window closes.
     *      This is the correct procedure for the most serious category of slash — the
     *      strongest penalty should also carry the strongest procedural protection.
     */
    function slashForFraud(
        uint256 workflowId,
        address escrowContract,
        address resolver,
        bytes calldata evidence
    ) external override onlyRole(ROLE_TIMELOCK) returns (uint256 slashId) {
        // Reset tracking (will be used when executeSlash is called, not here)
        _currentSlashStableAmount = 0;
        _currentSlashSewAmount = 0;

        // Check if already slashed for this workflow
        if (workflowSlashed[escrowContract][workflowId][resolver]) {
            return 0; // Already slashed, skip
        }

        // Check circuit breaker
        if (circuitBreakerActive) {
            emit SlashCapEnforced(resolver, 0, 0, 'Circuit breaker active');
            return 0;
        }

        // Verify fraud slash percentage is configured
        if (slashConfig.fraudSlashBps == 0) revert FraudSlashingNotEnabled();

        // Determine slash reason and amount
        SlashReason reason = SlashReason.FRAUD;
        uint256 slashAmount = _calculateSlashAmount(resolver, reason);

        // Check if slash would exceed caps
        slashAmount = _enforceSlashCaps(resolver, slashAmount);

        if (slashAmount == 0) {
            return 0; // Cap reached, skip slash
        }

        // Create PENDING slash — NOT executed immediately.
        // Resolver may call appealSlash() within the appeal window.
        // After the window (or after a rejected appeal), ROLE_TIMELOCK calls executeSlash().
        slashId = _nextSlashId++;

        slashEvents[slashId] = SlashEvent({
            slashId: slashId,
            workflowId: workflowId,
            escrowContract: escrowContract,
            resolver: resolver,
            reason: reason,
            amount: slashAmount,
            proposedAt: block.timestamp,
            executedAt: 0,
            appealDeadline: block.timestamp + slashConfig.appealWindow,
            status: SlashStatus.PENDING,
            proposer: _msgSender(),
            evidence: evidence
        });

        // Mark as slashed immediately — prevents double-slashing during the appeal window.
        workflowSlashed[escrowContract][workflowId][resolver] = true;

        // Freeze resolver now to lock stake during the appeal window.
        _freezeResolver(resolver);

        emit SlashProposed(slashId, workflowId, resolver, reason, slashAmount, _msgSender());
        _recordPendingSlash(resolver);
        return slashId;
    }

    // ============ Internal Functions ============

    /**
     * @notice Execute waterfall slash: resolver bond first, then senior coverage
     * @return resolverSlashed Amount slashed from resolver
     * @return seniorSlashed Amount slashed from senior
     * @return senior Address of senior (if any)
     */
    function _executeWaterfallSlash(
        address resolver,
        uint256 slashAmount,
        address escrowContract,
        uint256 workflowId
    ) internal returns (uint256 resolverSlashed, uint256 seniorSlashed, address senior) {
        // Get resolver's stake info
        IStakingModule.StakeInfo memory stakeInfo = stakingModule.getStakeInfo(resolver);

        // Get delegation info (if junior)
        IStakingModule.DelegationInfo memory delegation;
        uint8 tier = stakingModule.resolverTier(resolver);

        if (tier == 0) {
            // Junior resolver - check for delegation
            delegation = _findDelegation(resolver);
        }

        // Calculate waterfall
        // Free stake plus this workflow's own lock is slashable. Other active
        // assignments remain fully backed and cannot be consumed by this slash.
        uint256 assignmentLock = stakingModule.lockedStakes(escrowContract, workflowId, resolver);
        uint256 availableStake = stakeInfo.availableStake + assignmentLock;

        uint256 resolverTarget = slashAmount < availableStake ? slashAmount : availableStake;
        resolverSlashed = _slashResolverStake(resolver, resolverTarget, escrowContract, workflowId);
        uint256 remaining = slashAmount - resolverSlashed;

        if (delegation.active && remaining > 0) {
            senior = delegation.delegatee;
            IStakingModule.StakeInfo memory seniorStake = stakingModule.getStakeInfo(senior);
            seniorSlashed = remaining < seniorStake.availableStake ? remaining : seniorStake.availableStake;
            if (seniorSlashed > 0) _slashSeniorCoverage(senior, seniorSlashed, resolver);
        } else {
            seniorSlashed = 0;
            senior = address(0);
        }
    }

    /**
     * @notice Record a pending slash and update senior risk counts
     */
    function _recordPendingSlash(address resolver) internal {
        pendingSlashCount[resolver]++;
        totalPendingSlashCount++;
        
        // Update senior if applicable
        IStakingModule.DelegationInfo memory delegation = _findDelegation(resolver);
        if (delegation.active && delegation.delegatee != address(0)) {
            juniorsPendingSlashCount[delegation.delegatee]++;
        }
    }

    /**
     * @notice Clear a pending slash and update senior risk counts
     */
    function _clearPendingSlash(address resolver) internal {
        if (pendingSlashCount[resolver] > 0) {
            pendingSlashCount[resolver]--;
            totalPendingSlashCount--;
        }
        
        // Update senior if applicable
        IStakingModule.DelegationInfo memory delegation = _findDelegation(resolver);
        if (delegation.active && delegation.delegatee != address(0)) {
            if (juniorsPendingSlashCount[delegation.delegatee] > 0) {
                juniorsPendingSlashCount[delegation.delegatee]--;
            }
        }
    }

    /**
     * @notice Calculate slash amount based on reason
     */
    function _calculateSlashAmount(
        address resolver,
        SlashReason reason
    ) internal view returns (uint256) {
        IStakingModule.StakeInfo memory stakeInfo = stakingModule.getStakeInfo(resolver);
        uint256 totalStake = stakeInfo.totalStake;

        uint256 penaltyBps;

        if (reason == SlashReason.TIMEOUT_ACCEPT) {
            penaltyBps = PENALTY_MISSED_ACCEPT; // 25 bps (0.25%)
        } else if (reason == SlashReason.TIMEOUT_RESOLVE) {
            // Check if this is a repeat offense in the same epoch
            EpochSlashTracker storage epochTracker = epochSlashTrackers[resolver];
            uint256 currentEpochStart = (block.timestamp / EPOCH_LENGTH) * EPOCH_LENGTH; // forge-lint: disable-line(divide-before-multiply)
            
            // If resolver already slashed in this epoch, use repeat penalty
            if (epochTracker.epochStart == currentEpochStart && epochTracker.slashCount > 0) {
                penaltyBps = PENALTY_REPEAT_RESOLVE; // 500 bps (5%) for repeat
            } else {
                penaltyBps = PENALTY_MISSED_RESOLVE; // 200 bps (2%) for first offense
            }
        } else if (reason == SlashReason.REVERSAL) {
            penaltyBps = slashConfig.reversalSlashBps;
        } else if (reason == SlashReason.FRAUD) {
            penaltyBps = slashConfig.fraudSlashBps;
        } else {
            penaltyBps = PENALTY_REPEAT_RESOLVE; // Use repeat penalty as fallback
        }

        uint256 slashAmount = (totalStake * penaltyBps) / BASIS_POINTS;

        // Enforce per-offense cap
        uint256 maxPerOffense = (totalStake * MAX_SLASH_PER_OFFENSE) / BASIS_POINTS;
        if (slashAmount > maxPerOffense) {
            slashAmount = maxPerOffense;
        }

        return slashAmount;
    }

    /**
     * @notice Enforce slash caps (per-period limit and per-epoch limit)
     */
    function _enforceSlashCaps(
        address resolver,
        uint256 requestedSlash
    ) internal returns (uint256 actualSlash) {
        SlashPeriodTracker storage tracker = slashTrackers[resolver];
        EpochSlashTracker storage epochTracker = epochSlashTrackers[resolver];

        // Check if new period
        if (block.timestamp >= tracker.periodStart + slashConfig.slashPeriod) {
            // Reset period
            tracker.periodStart = block.timestamp;
            tracker.totalSlashedInPeriod = 0;
        }

        // Check if new epoch (v3 epoch-based caps)
        uint256 currentEpochStart = (block.timestamp / EPOCH_LENGTH) * EPOCH_LENGTH; // forge-lint: disable-line(divide-before-multiply)
        if (epochTracker.epochStart != currentEpochStart) {
            // Reset epoch
            epochTracker.epochStart = currentEpochStart;
            epochTracker.totalSlashedInEpoch = 0;
            epochTracker.slashCount = 0;
        }

        // Get resolver's total stake and tier
        IStakingModule.StakeInfo memory stakeInfo = stakingModule.getStakeInfo(resolver);
        uint256 totalStake = stakeInfo.totalStake;
        uint8 tier = stakingModule.resolverTier(resolver);

        // Calculate max allowed in period (legacy cap)
        uint256 maxInPeriod = (totalStake * slashConfig.maxSlashPerPeriod) / BASIS_POINTS;
        uint256 remainingInPeriod = maxInPeriod > tracker.totalSlashedInPeriod
            ? maxInPeriod - tracker.totalSlashedInPeriod
            : 0;

        // Calculate max allowed in epoch (v3 cap)
        uint256 epochCapBps = (tier == 1) ? SENIOR_SLASH_CAP_BPS : RESOLVER_SLASH_CAP_BPS;
        uint256 maxInEpoch = (totalStake * epochCapBps) / BASIS_POINTS;
        uint256 remainingInEpoch = maxInEpoch > epochTracker.totalSlashedInEpoch
            ? maxInEpoch - epochTracker.totalSlashedInEpoch
            : 0;

        // Enforce both caps (use the more restrictive)
        uint256 maxAllowed = remainingInPeriod < remainingInEpoch ? remainingInPeriod : remainingInEpoch;

        if (requestedSlash > maxAllowed) {
            actualSlash = maxAllowed;
            string memory reason = remainingInPeriod < remainingInEpoch ? 'Period cap reached' : 'Epoch cap reached';
            emit SlashCapEnforced(resolver, requestedSlash, actualSlash, reason);
        } else {
            actualSlash = requestedSlash;
        }

        // Update trackers
        tracker.totalSlashedInPeriod += actualSlash;
        epochTracker.totalSlashedInEpoch += actualSlash;
        epochTracker.slashCount++;
        epochTracker.lastSlashTime = block.timestamp;
    }

    // Track slashed token amounts for distribution
    uint256 private _currentSlashStableAmount;
    uint256 private _currentSlashSewAmount;

    /**
     * @notice Slash resolver's stake (real implementation)
     */
    function _slashResolverStake(
        address resolver,
        uint256 amount,
        address escrowContract,
        uint256 workflowId
    ) internal returns (uint256 amountSlashedUSD) {
        if (amount == 0) return 0;

        uint256 effectiveBefore = stakingModule.getStakeInfo(resolver).totalStake;

        // Slash free stake and only collateral reserved for this workflow.
        (uint256 stableSlashed, uint256 sewSlashed) = stakingModule.slashForAssignment(
            resolver, amount, escrowContract, workflowId
        );

        // Track amounts for distribution
        _currentSlashStableAmount += stableSlashed;
        _currentSlashSewAmount += sewSlashed;
        uint256 effectiveAfter = stakingModule.getStakeInfo(resolver).totalStake;
        amountSlashedUSD = effectiveBefore > effectiveAfter ? effectiveBefore - effectiveAfter : 0;
    }

    /**
     * @notice Slash senior's coverage (real implementation)
     */
    function _slashSeniorCoverage(address senior, uint256 amount, address slashedFor) internal {
        if (amount == 0) return;

        // Call staking module to slash senior's coverage
        (uint256 stableSlashed, uint256 sewSlashed) = stakingModule.slashCoverage(
            senior,
            amount,
            slashedFor
        );

        // Track amounts for distribution
        _currentSlashStableAmount += stableSlashed;
        _currentSlashSewAmount += sewSlashed;
    }

    /**
     * @notice Find delegation for a resolver
     */
    function _findDelegation(
        address resolver
    ) internal view returns (IStakingModule.DelegationInfo memory) {
        return stakingModule.getActiveDelegation(resolver);
    }

    /**
     * @notice Distribute slashed funds
     */
    function _distributeSlashedFunds(
        uint256 amount,
        SlashReason reason,
        uint256 workflowId
    ) internal returns (SlashDistribution memory distribution) {
        distribution.toInsurancePool = (amount * 5000) / BASIS_POINTS;
        distribution.toProtocol = (amount * 3000) / BASIS_POINTS;
        distribution.toCounterParty = 0;
        distribution.toSlashProposer = 0;

        // Explicitly account for residual stable retained by policy (currently 20%).
        // Keeps accounting transparent instead of implicit balance drift.
        uint256 distributed =
            distribution.toInsurancePool +
            distribution.toProtocol +
            distribution.toCounterParty +
            distribution.toSlashProposer;
        if (distribution.toProtocol > 0) {
            protocolSlashReserves += distribution.toProtocol;
            emit ProtocolSlashReserveUpdated(
                distribution.toProtocol, protocolSlashReserves, workflowId
            );
        }
        uint256 retained = amount > distributed ? amount - distributed : 0;
        if (retained > 0) {
            retainedSlashReserves += retained;
            emit SlashReservesUpdated(retained, retainedSlashReserves, workflowId);
        }

        // Transfer insurance pool portion to vault
        if (amount > 0 && distribution.toInsurancePool > 0 && address(insurancePoolVault) != address(0)) {
            stableToken.safeTransfer(address(insurancePoolVault), distribution.toInsurancePool);
            insurancePoolVault.recordDeposit(distribution.toInsurancePool, reason, workflowId, address(0));
        }

        // Burn any slashed SEW received from the staking module for this slash
        _handleSlashedSEW(workflowId);

        return distribution;
    }

    /// @notice Pay a previously recorded, custody-backed protocol share to its approved recipient.
    /// @dev Governance may withdraw only the explicitly accrued protocol liability.
    function withdrawProtocolSlashReserve(address recipient, uint256 amount) external onlyRole(ROLE_TIMELOCK) {
        if (recipient == address(0)) revert ZeroAddress('recipient');
        uint256 available = protocolSlashReserves;
        if (amount > available) revert ProtocolSlashReserveExceeded(amount, available);
        protocolSlashReserves = available - amount;
        stableToken.safeTransfer(recipient, amount);
        emit ProtocolSlashReserveWithdrawn(recipient, amount, protocolSlashReserves);
    }

    /**
     * @notice Handle slashed SEW from the staking module (burn)
     */
    function _handleSlashedSEW(uint256 workflowId) internal {
        uint256 amount = _currentSlashSewAmount;
        if (amount == 0) return;

        IERC20 sew = IERC20(stakingModule.sewToken());

        // Try to burn (preferred: reduces totalSupply)
        (bool ok, ) = address(sew).call(abi.encodeWithSignature('burn(uint256)', amount));
        if (ok) {
            emit SlashedSEWHandled(workflowId, amount, true);
            return;
        }

        // Fallback: transfer to dead address (effective burn)
        sew.safeTransfer(DEAD_BURN_ADDRESS, amount);
        emit SlashedSEWHandled(workflowId, amount, false);
    }

    /**
     * @notice Freeze resolver (prevents withdrawal during slash processing)
     */
    function _freezeResolver(address resolver) internal {
        EpochSlashTracker storage epochTracker = epochSlashTrackers[resolver];
        uint256 currentEpochStart = (block.timestamp / EPOCH_LENGTH) * EPOCH_LENGTH; // forge-lint: disable-line(divide-before-multiply)
        
        // Determine freeze duration based on context
        uint256 freezeDuration;
        
        // Check if this is a repeated offense in the same epoch
        if (epochTracker.epochStart == currentEpochStart && epochTracker.slashCount > 1) {
            freezeDuration = FREEZE_DURATION_REPEATED; // 7 days
        } else {
            freezeDuration = FREEZE_DURATION_SEVERE; // 72 hours
        }
        
        frozenUntil[resolver] = block.timestamp + freezeDuration;
        emit ResolverFrozen(resolver, frozenUntil[resolver]);
    }

    /**
     * @notice Update unavailability stats (for circuit breaker)
     */
    function _updateUnavailabilityStats(address resolver, bool unavailable) internal {
        UnavailabilityStats storage stats = unavailabilityStats;
        stats.lastUpdate = block.timestamp;

        if (unavailable) {
            // Idempotent increment: count resolver as unavailable only once.
            if (!resolverUnavailable[resolver]) {
                resolverUnavailable[resolver] = true;
                stats.unavailableCount++;
            }
        } else {
            // Idempotent decrement: only decrement if resolver was marked unavailable.
            if (resolverUnavailable[resolver]) {
                resolverUnavailable[resolver] = false;
                if (stats.unavailableCount > 0) {
                    stats.unavailableCount--;
                }
            }
        }

        if (stats.totalResolvers > 0) {
            uint256 unavailablePercentage = (stats.unavailableCount * BASIS_POINTS) /
                stats.totalResolvers;

            if (unavailablePercentage >= MASS_UNAVAILABILITY_THRESHOLD) {
                _triggerCircuitBreaker('Mass unavailability detected');
                emit MassUnavailabilityDetected(
                    stats.unavailableCount,
                    stats.totalResolvers,
                    unavailablePercentage
                );
            }
        }
    }

    /**
     * @notice Trigger circuit breaker
     */
    function _triggerCircuitBreaker(string memory reason) internal {
        if (!circuitBreakerActive) {
            circuitBreakerActive = true;
            lastCircuitBreakerTrigger = block.timestamp;
            emit CircuitBreakerActivated(reason);
        }
    }

    // ============ Query Functions ============

    function getSlashEvent(uint256 slashId) external view override returns (SlashEvent memory) {
        return slashEvents[slashId];
    }

    function getSlashAppeal(uint256 slashId) external view override returns (SlashAppeal memory) {
        return slashAppeals[slashId];
    }

    function calculateSlashAmount(
        address resolver,
        SlashReason reason
    ) external view override returns (uint256) {
        return _calculateSlashAmount(resolver, reason);
    }

    function getSlashableStake(address resolver) external view override returns (uint256) {
        IStakingModule.StakeInfo memory stakeInfo = stakingModule.getStakeInfo(resolver);
        return stakeInfo.availableStake;
    }

    function getSlashedInPeriod(address resolver) external view override returns (uint256) {
        return slashTrackers[resolver].totalSlashedInPeriod;
    }

    function getSlashConfig() external view override returns (SlashConfig memory) {
        return slashConfig;
    }

    function canAppeal(uint256 slashId) external view override returns (bool) {
        SlashEvent storage slashEvent = slashEvents[slashId];
        return
            slashEvent.status == SlashStatus.PENDING &&
            block.timestamp <= slashEvent.appealDeadline &&
            slashAppeals[slashId].slashId == 0;
    }

    function canExecute(uint256 slashId) external view override returns (bool) {
        SlashEvent storage slashEvent = slashEvents[slashId];
        return
            slashEvent.status == SlashStatus.PENDING && block.timestamp > slashEvent.appealDeadline;
    }

    /**
     * @notice Check if a resolver has a pending slash proposal
     * @dev Also checks if a senior is at risk due to pending slashes of their juniors
     */
    function hasPendingSlash(address resolver) external view override returns (bool hasPending) {
        // Direct pending slash check (using optimized mapping)
        if (pendingSlashCount[resolver] > 0) return true;

        // Senior risk check: if any junior has a pending slash that could hit this senior
        if (juniorsPendingSlashCount[resolver] > 0) return true;

        return false;
    }

    function getInsurancePoolBalance() external view override returns (uint256) {
        if (address(insurancePoolVault) != address(0)) {
            return insurancePoolVault.getTotalBalance();
        }
        return 0;
    }

    function isResolverFrozen(address resolver) external view returns (bool frozen, uint256 until) {
        frozen = block.timestamp < frozenUntil[resolver];
        until = frozenUntil[resolver];
    }

    // ============ Distribution Functions ============

    function calculateDistribution(
        uint256 amount,
        SlashReason /* reason */
    ) external pure override returns (SlashDistribution memory) {
        return SlashDistribution({
            toProtocol: (amount * 3000) / BASIS_POINTS,
            toCounterParty: 0,
            toInsurancePool: (amount * 5000) / BASIS_POINTS,
            toSlashProposer: 0
        });
    }

    function claimInsurancePayout(
        uint256 /* workflowId */,
        address /* to */,
        uint256 /* amount */
    ) external pure override {
        revert('Use InsurancePoolVault.proposePayout() instead');
    }

    // ============ Admin Functions ============

    function setSlashPercentage(SlashReason reason, uint256 bps) external override onlyRole(ROLE_TIMELOCK) {
        if (bps > BASIS_POINTS) revert InvalidBps(bps, BASIS_POINTS);
        // Vindication currently records an unfunded USD receivable. Keep this
        // penalty disabled at the contract boundary until a funded, single-use
        // redemption path is implemented and independently qualified.
        if (reason == SlashReason.REVERSAL && bps != 0) {
            revert ReversalSlashingRequiresFundedRedemption();
        }

        uint256 oldBps;

        if (reason == SlashReason.TIMEOUT_ACCEPT || reason == SlashReason.TIMEOUT_RESOLVE) {
            oldBps = slashConfig.timeoutSlashBps;
            slashConfig.timeoutSlashBps = bps;
        } else if (reason == SlashReason.REVERSAL) {
            oldBps = slashConfig.reversalSlashBps;
            slashConfig.reversalSlashBps = bps;
        } else {
            oldBps = slashConfig.fraudSlashBps;
            slashConfig.fraudSlashBps = bps;
        }

        emit SlashConfigUpdated(reason, oldBps, bps);
    }

    function setMaxSlashPerPeriod(uint256 max, uint256 period) external override onlyRole(ROLE_TIMELOCK) {
        uint256 oldMax = slashConfig.maxSlashPerPeriod;
        uint256 oldPeriod = slashConfig.slashPeriod;
        slashConfig.maxSlashPerPeriod = max;
        slashConfig.slashPeriod = period;
        emit MaxSlashPerPeriodUpdated(oldMax, oldPeriod, max, period);
    }

    function setAppealWindow(uint256 window) external override onlyRole(ROLE_TIMELOCK) {
        uint256 old = slashConfig.appealWindow;
        slashConfig.appealWindow = window;
        emit AppealWindowUpdated(old, window);
    }

    function setAppealBond(uint256 bond) external override onlyRole(ROLE_TIMELOCK) {
        uint256 old = slashConfig.appealBond;
        slashConfig.appealBond = bond;
        emit AppealBondUpdated(old, bond);
    }

    function setAppealResolutionTimeout(uint256 timeout) external override onlyRole(ROLE_TIMELOCK) {
        require(timeout > 0, 'Appeal resolution timeout must be positive');
        uint256 old = slashConfig.appealResolutionTimeout;
        slashConfig.appealResolutionTimeout = timeout;
        emit AppealResolutionTimeoutUpdated(old, timeout);
    }

    function fundInsurancePool(uint256 amount) external override {
        if (address(insurancePoolVault) != address(0)) {
            stableToken.safeTransferFrom(_msgSender(), address(this), amount);
            stableToken.safeTransfer(address(insurancePoolVault), amount);
            insurancePoolVault.recordDeposit(amount, SlashReason.TIMEOUT_ACCEPT, 0, address(0));
        }
    }

    /**
     * @notice Set insurance pool vault (governance)
     */
    function setInsurancePoolVault(address vault) external onlyRole(ROLE_TIMELOCK) {
        address old = address(insurancePoolVault);
        insurancePoolVault = InsurancePoolVault(vault);
        emit InsurancePoolVaultUpdated(old, vault);
    }

    function triggerCircuitBreaker(string memory reason) external override onlyRole(ROLE_TIMELOCK) {
        _triggerCircuitBreaker(reason);
    }

    function resetCircuitBreaker() external override onlyRole(ROLE_TIMELOCK) {
        uint256 availableAt = lastCircuitBreakerTrigger + CIRCUIT_BREAKER_COOLDOWN;
        if (block.timestamp < availableAt) {
            revert CooldownNotPassed(availableAt, block.timestamp);
        }
        circuitBreakerActive = false;
        emit CircuitBreakerDeactivated();
    }

    function unfreezeResolver(address resolver) external onlyRole(ROLE_TIMELOCK) {
        frozenUntil[resolver] = 0;
        _updateUnavailabilityStats(resolver, false);
        emit ResolverUnfrozen(resolver);
    }

    function setUnavailabilityStats(
        uint256 totalResolvers,
        uint256 unavailableCount
    ) external onlyRole(ROLE_TIMELOCK) {
        unavailabilityStats.totalResolvers = totalResolvers;
        unavailabilityStats.unavailableCount = unavailableCount;
        unavailabilityStats.lastUpdate = block.timestamp;
        emit UnavailabilityStatsUpdated(totalResolvers, unavailableCount, unavailabilityStats.lastUpdate);
    }
}
