// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import "./interfaces/IBondTokenRegistry.sol";
import "../../../packages/sew-core/contracts/shared/interfaces/IIncentiveModule.sol";
import "../../../packages/sew-core/contracts/modules/decentralized-resolution-module/DecentralizedResolverStructs.sol";

/**
 * @title DRMStorageBase
 * @notice Shared storage layout for DecentralizedResolutionModule and DRMAdminFacet.
 * @dev CRITICAL: Both DRM and DRMAdminFacet must inherit this contract in the same
 *      linearization position so that all storage slots align perfectly for delegatecall.
 *      Never reorder, insert, or remove variables — append only.
 */
abstract contract DRMStorageBase is DecentralizedResolverStructs {
    // ============ Role Constants ============
    bytes32 public constant ROLE_TIMELOCK = keccak256("ROLE_TIMELOCK");
    bytes32 public constant ROLE_GUARDIAN = keccak256("ROLE_GUARDIAN");

    // ============ Protocol Constants ============
    uint8 public constant MAX_ROUND = 2;
    uint256 public constant BASIS_POINTS_DENOMINATOR = 10000;
    uint256 public constant DEFAULT_DISPUTE_TIMEOUT = 7 days;
    uint256 public constant MAX_DISPUTE_TIMEOUT = 365 days;
    uint256 public constant ACCEPT_DEADLINE = 30 minutes;
    bytes32 public constant ROUTING_POLICY_ALGORITHM_ID = keccak256("DRM_ROUTING_POLICY");
    uint256 public constant ROUTING_POLICY_ALGORITHM_VERSION = 1;

    // ============ EMA Parameters ============
    uint256 public emaAlphaBps = 1000;
    uint256 public minEmaScoreThreshold = 500000;
    uint256 public maxTimeoutRateBps = 3000;

    // ============ Timeout Configuration ============
    uint256[3] public resolveDeadlines;
    uint256[3] public appealWindows;

    // ============ DR v2: Escalation Cost Configuration ============
    EscalationCostConfig public escalationCostConfig;
    PendingEscalationCostConfig internal _pendingEscalationCostConfig;

    // ============ DR v2: Bond Token Registry ============
    IBondTokenRegistry public bondTokenRegistry;

    // ============ Resolver Registry ============
    mapping(address => ResolverRole) public resolverRoles;
    mapping(address => bool) public isApprovedResolver;
    mapping(address => bool) public isApprovedSeniorResolver;
    address[] public approvedResolvers;
    address[] public approvedSeniorResolvers;

    // ============ Resolver Metadata ============
    mapping(address => ResolverMetadata) public resolverMetadata;
    mapping(address => mapping(uint256 => DisputeMetadata)) public disputeMetadata;
    uint256 public disputeTimeout = DEFAULT_DISPUTE_TIMEOUT;

    // ============ Escalation Configuration ============
    mapping(uint8 => EscalationConfig) public escalationConfig;
    mapping(uint8 => PendingEscalationConfig) internal _pendingEscalationConfig;

    // ============ Resolution Table ============
    mapping(bytes32 => ResolutionTableEntry) public resolutionTable;
    mapping(address => mapping(uint256 => bytes32)) public escrowCategory;
    mapping(bytes32 => uint256) public categoryResolverIndex;
    mapping(bytes32 => uint256) public categorySeniorResolverIndex;

    // ============ Resolver Tracking ============
    mapping(address => bool) public resolverActive;
    mapping(address => uint256) public resolverLastActive;
    mapping(address => uint256) public resolverActiveDisputes;
    mapping(address => ResolverCapacity) public resolverCapacity;
    mapping(address => ResolverStats) public resolverStats;
    mapping(address => uint256) public resolverIndex;
    mapping(address => uint256) public seniorResolverIndex;

    // ============ Protocol ============
    address public externalResolver;
    mapping(address => bool) public registeredEscrowContracts;
    IIncentiveModule public incentiveModule;
    bool public newAssignmentsPaused;

    // ============ Admin Facet Pointer ============
    // Defined here (not in DRM) so layout is identical between DRM and DRMAdminFacet.
    // DRMAdminFacet never reads this slot; DRM uses it for delegatecall routing.
    address public adminFacet;

    // ============ DR v3: Staking Module ============
    // Address of the resolver staking module for capacity enforcement.
    // When set, initializeDisputeWithCategory checks escrow value against
    // the resolver's maximum case capacity (getMaxEscrowPerCase).
    // Only appended — do not reorder preceding slots.
    address public stakingModule;

    // ============ DR v3: Slashing Module ============
    // Address of the resolver slashing module for penalty enforcement.
    // When set, recordResolution and recordReversal automatically trigger
    // reversal slashing and vindication restoration.
    // Only appended — do not reorder preceding slots.
    address public slashingModule;

    // ============ Versioned Resolution Configurations ==========
    // Append-only snapshots. Existing workflows retain their bound version even if deprecated.
    mapping(uint256 => ResolutionConfig) internal _resolutionConfigs;
    uint256 public resolutionConfigCount;
    uint256 public activeResolutionConfigVersion;
    mapping(address => mapping(uint256 => uint256)) public workflowResolutionConfigVersion;
    // Governance may keep a published policy unavailable for new workflows.
    mapping(uint256 => bool) public resolutionConfigSelectable;

    // Prepared handoffs are transient authority only. They do not change the
    // active resolver until the escrow commits the returned Kleros dispute ID.
    struct PreparedKlerosHandoff {
        bytes32 handoffRoot;
        bytes32 resolutionQuoteRoot;
        bytes32 klerosConfigRoot;
        address successorResolver;
        uint8 predecessorRound;
        bool exists;
    }
    mapping(address => mapping(uint256 => PreparedKlerosHandoff)) internal _preparedKlerosHandoffs;
    // Stored as id + 1 so a valid external dispute id of zero is distinguishable.
    mapping(address => mapping(uint256 => uint256)) public klerosDisputeIdForWorkflow;
    mapping(address => mapping(uint256 => bytes32)) internal _klerosConfigRootForWorkflow;
    // USD-18 exposure is retained for every workflow so assignments across
    // appeals and timeout replacement lock the same coverage amount.
    mapping(address => mapping(uint256 => uint256)) public workflowStakeExposureUSD;
    mapping(address => mapping(uint256 => address)) public workflowStakeResolver;
    mapping(address => mapping(uint256 => mapping(uint8 => bool))) public reversalProcessed;
    mapping(address => mapping(uint256 => uint64)) public klerosHandoffCommittedAt;
    uint256 public activeDisputeCount;
    // Capacity is held by an exact active workflow assignment. This prevents
    // duplicate or cross-workflow releases from decrementing aggregate counters.
    mapping(address => mapping(uint256 => address)) public workflowCapacityResolver;
    mapping(address => mapping(uint256 => uint8)) public workflowCapacityRound;
    mapping(address => mapping(uint256 => bool)) public workflowCapacityAssignmentActive;

    // Append-only lifecycle bindings: module identity and bond obligations are
    // fixed to each dispute/appeal transition even when global defaults rotate.
    mapping(address => mapping(uint256 => IIncentiveModule)) public workflowIncentiveModule;
    mapping(address => mapping(uint256 => bool)) public workflowIncentiveModuleBound;
    mapping(address => mapping(uint256 => mapping(uint8 => bool))) public workflowAppealBondRequired;
    // Per-escrow obligation count used to preserve lifecycle callbacks during
    // deregistration. Append-only for proxy storage compatibility.
    mapping(address => uint256) public activeDisputeCountByEscrow;

    function _resolutionConfig(address escrowContract, uint256 workflowId)
        internal
        view
        returns (ResolutionConfig storage config)
    {
        uint256 version = workflowResolutionConfigVersion[escrowContract][workflowId];
        if (version == 0) version = activeResolutionConfigVersion;
        config = _resolutionConfigs[version];
    }

    function _incentiveModuleFor(address escrowContract, uint256 workflowId) internal view returns (IIncentiveModule) {
        if (workflowIncentiveModuleBound[escrowContract][workflowId]) {
            return workflowIncentiveModule[escrowContract][workflowId];
        }
        return incentiveModule;
    }

    function _resolutionConfigRoot(ResolutionConfig memory config) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                "DRM_RESOLUTION_CONFIG_V1",
                block.chainid,
                address(this),
                config.resolveDeadlines,
                config.appealWindows,
                config.escalationConfigs,
                config.escalationCostConfig,
                config.externalResolver,
                config.bondAssetFixed,
                config.categoryKeys,
                config.routingPolicyAlgorithmId,
                config.routingPolicyAlgorithmVersion,
                config.minEmaScoreThreshold,
                config.maxTimeoutRateBps,
                config.weightingMode,
                config.categoryRouteBehavior
            )
        );
    }

    function _storeResolutionConfig(uint256 version, ResolutionConfig memory config) internal {
        config.deprecated = false;
        config.root = _resolutionConfigRoot(config);
        _resolutionConfigs[version] = config;
    }
}
