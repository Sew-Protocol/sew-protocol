// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import './ResolverIncentiveModule.sol';
import '../../../shared/interfaces/IBondLedger.sol';
import '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';

/**
 * @title ResolverIncentiveModuleV2BondLedger
 * @notice BondLedger-backed compatibility facade for DR v2 incentive module.
 * @dev Substitutes BondLedger for the embedded appeal-bond custody and settlement
 *      that ResolverIncentiveModule keeps inline. Behavioural semantics (bond
 *      amounts, refund recipients, resolver allocations, rounding, forfeiture
 *      reserve, metrics, legacy events) are preserved by delegating custody and
 *      exact settlement to BondLedger while retaining Sew-specific allocation
 *      computation, resolver tracking, metrics, and events in this contract.
 */
contract ResolverIncentiveModuleV2BondLedger is ResolverIncentiveModule {
    using SafeERC20 for IERC20;

    bytes32 private constant APPEAL_BOND_TERMS_DOMAIN = keccak256("SEW_APPEAL_BOND_TERMS_V1");
    bytes32 private constant APPEAL_BOND_CONTEXT_DOMAIN = keccak256("SEW_APPEAL_BOND_CONTEXT_V1");

    IBondLedger public immutable bondLedger;

    /// @notice Protocol address receiving forfeited bond principal as a reserve.
    /// @dev BondLedger tracks forfeited principal in its own forfeitedBondReserve.
    address public constant FORFEIT_DESTINATION = address(0x000000000000000000000000000000000000dEaD);

    error BondLedgerRequired();

    constructor(
        address initialOwner,
        address initialLibrary,
        address bondLedgerAddr
    ) ResolverIncentiveModule(initialOwner, initialLibrary) {
        if (bondLedgerAddr == address(0)) revert BondLedgerRequired();
        bondLedger = IBondLedger(bondLedgerAddr);
    }

    // ============ Posting ============

    function recordAppealBond(
        uint256 workflowId,
        address escrowContract,
        address depositor,
        address escalatedBy,
        uint256 amount,
        address token,
        uint8 round
    ) external payable override onlyEscrowContractFor(escrowContract) {
        require(depositor != address(0), 'Invalid depositor');
        require(escalatedBy != address(0), 'Invalid escalatedBy');
        require(amount > 0, 'Invalid amount');
        require(round > 0 && round <= 2, 'Invalid round');

        bytes32 bondId = _bondId(escrowContract, workflowId, round);
        require(!bondLedger.hasBond(bondId), 'Bond already exists');

        if (token == address(0)) {
            require(msg.value == amount, 'ETH amount mismatch');
            require(depositor == escalatedBy, 'Depositor must be escalator for ETH bonds');
            bondLedger.postBond{value: amount}(
                bondId, escrowContract, escalatedBy, escalatedBy, address(0), amount,
                _bondContext(escrowContract, workflowId, round),
                _bondTermsHash(escrowContract, workflowId, round, depositor, escalatedBy, address(0), amount)
            );
        } else {
            _requirePayoutToken(escrowContract, workflowId, token);
            // Pull from depositor into this facade (depositor approves the facade),
            // then approve BondLedger so it can take custody.
            IERC20(token).safeTransferFrom(depositor, address(this), amount);
            IERC20(token).safeIncreaseAllowance(address(bondLedger), amount);
            bondLedger.postBond(
                bondId, escrowContract, escalatedBy, address(this), token, amount,
                _bondContext(escrowContract, workflowId, round),
                _bondTermsHash(escrowContract, workflowId, round, depositor, escalatedBy, token, amount)
            );
            IERC20(token).forceApprove(address(bondLedger), 0);
        }

        totalBondsPosted += amount;
        escalationDepthHistogram[round]++;

        emit AppealBondRecorded(workflowId, round, depositor, amount, token);
    }

    // ============ Settlement ============

    function distributeAppealBond(
        uint256 workflowId,
        address escrowContract,
        uint8 round,
        bool outcomeFlipped
    ) external override nonReentrant onlyResolutionModule {
        require(round < 2, 'Invalid round - no higher round');
        uint8 bondRound = round + 1;
        bytes32 bondId = _bondId(escrowContract, workflowId, bondRound);

        IBondLedger.BondPosition memory pos = bondLedger.getBond(bondId);
        require(pos.principal > 0, 'No bond recorded');

        if (outcomeFlipped) {
            // Appeal succeeded - refund to economic payer (escalator)
            IBondLedger.Allocation[] memory allocs = new IBondLedger.Allocation[](1);
            allocs[0] = IBondLedger.Allocation(pos.payer, pos.principal);
            bondLedger.settleBond(
                bondId, allocs, IBondLedger.SettlementKind.REFUND,
                IBondLedger.DispositionCauseType.RULING_OUTCOME,
                _rulingCauseRoot(escrowContract, workflowId, round, true)
            );
            totalBondsRefunded += pos.principal;
            emit AppealBondRefundClaimable(workflowId, bondRound, pos.payer, pos.principal, pos.asset);
        } else {
            // Appeal failed - pay to resolvers from prior round, or forfeit if none
            (address[] memory resolvers, uint256 count) = _eligibleResolvers(escrowContract, workflowId, round);
            if (count == 0) {
                IBondLedger.Allocation[] memory allocs = new IBondLedger.Allocation[](1);
                allocs[0] = IBondLedger.Allocation(FORFEIT_DESTINATION, pos.principal);
                bondLedger.settleBond(
                    bondId, allocs, IBondLedger.SettlementKind.FORFEIT,
                    IBondLedger.DispositionCauseType.RULING_OUTCOME,
                    _rulingCauseRoot(escrowContract, workflowId, round, false)
                );
                totalBondsForfeited += pos.principal;
                emit AppealBondForfeited(workflowId, round, pos.principal, pos.asset, 'No resolvers');
            } else {
                uint256 amountPerResolver = pos.principal / count;
                uint256 remainder = pos.principal % count;
                IBondLedger.Allocation[] memory allocs = new IBondLedger.Allocation[](count);
                for (uint256 i = 0; i < count; i++) {
                    uint256 payment = amountPerResolver;
                    if (i < remainder) payment += 1;
                    allocs[i] = IBondLedger.Allocation(resolvers[i], payment);
                }
                _sortAllocationsByRecipient(allocs);
                bondLedger.settleBond(
                    bondId, allocs, IBondLedger.SettlementKind.RESOLVER_PAYOUT,
                    IBondLedger.DispositionCauseType.RULING_OUTCOME,
                    _rulingCauseRoot(escrowContract, workflowId, round, false)
                );
                totalBondsPaidToResolvers += pos.principal;
                emit AppealBondPaidToResolvers(workflowId, round, resolvers, pos.principal, pos.asset);
            }
        }
    }

    function forfeitAppealBondLedger(
        uint256 workflowId,
        address escrowContract,
        uint8 round,
        string calldata reason
    ) external nonReentrant onlyResolutionModule {
        bytes32 bondId = _bondId(escrowContract, workflowId, round);
        IBondLedger.BondPosition memory pos = bondLedger.getBond(bondId);
        require(pos.principal > 0, 'No bond recorded');

        IBondLedger.Allocation[] memory allocs = new IBondLedger.Allocation[](1);
        allocs[0] = IBondLedger.Allocation(FORFEIT_DESTINATION, pos.principal);
        bondLedger.settleBond(
            bondId, allocs, IBondLedger.SettlementKind.FORFEIT,
            IBondLedger.DispositionCauseType.EXPLICIT_FORFEIT,
            keccak256(abi.encode("EXPLICIT_FORFEIT", escrowContract, workflowId, round, reason))
        );

        totalBondsForfeited += pos.principal;
        emit AppealBondForfeited(workflowId, round, pos.principal, pos.asset, reason);
    }

    function onDisputeFinalized(
        uint256 workflowId,
        address escrowContract,
        uint8 finalRound,
        ResolutionOutcome finalDecision
    ) external override onlyResolutionModule {
        // Infrastructure, timeout, and mutual-agreement closures do not
        // establish an adverse merits outcome: refund any still-pending bond.
        // A merits-finalized case retains the protocol's forfeiture policy.
        for (uint8 round = 0; round <= finalRound; round++) {
            bytes32 bondId = _bondId(escrowContract, workflowId, round);
            if (!bondLedger.hasBond(bondId)) continue;
            IBondLedger.BondPosition memory pos = bondLedger.getBond(bondId);
            if (uint8(pos.status) != uint8(IBondLedger.BondStatus.PENDING)) continue;

            IBondLedger.Allocation[] memory allocs = new IBondLedger.Allocation[](1);
            bytes32 causeRoot = keccak256(
                abi.encode("DISPUTE_FINALIZED", escrowContract, workflowId, finalRound, finalDecision)
            );
            if (finalDecision == ResolutionOutcome.NONE) {
                allocs[0] = IBondLedger.Allocation(pos.payer, pos.principal);
                bondLedger.settleBond(
                    bondId, allocs, IBondLedger.SettlementKind.REFUND,
                    IBondLedger.DispositionCauseType.DISPUTE_FINALIZED, causeRoot
                );
                totalBondsRefunded += pos.principal;
                emit AppealBondRefundClaimable(workflowId, round, pos.payer, pos.principal, pos.asset);
            } else {
                allocs[0] = IBondLedger.Allocation(FORFEIT_DESTINATION, pos.principal);
                bondLedger.settleBond(
                    bondId, allocs, IBondLedger.SettlementKind.FORFEIT,
                    IBondLedger.DispositionCauseType.DISPUTE_FINALIZED, causeRoot
                );
                totalBondsForfeited += pos.principal;
                emit AppealBondForfeited(workflowId, round, pos.principal, pos.asset, "Finalize cleanup");
            }
        }
    }

    // ============ Claims ============

    /// @notice Claim refund liabilities for one asset; the emitted token is the
    ///         asset recorded in each matching BondLedger position.
    function claimBondRefundLedger(uint256 workflowId, address escrowContract, address token) external nonReentrant {
        uint256 total;
        for (uint8 round = 1; round <= 2; round++) {
            bytes32 bondId = _bondId(escrowContract, workflowId, round);
            uint256 amt = bondLedger.getClaimable(bondId, _msgSender());
            if (amt > 0) {
                IBondLedger.BondPosition memory pos = bondLedger.getBond(bondId);
                if (pos.asset != token) continue;
                // Claim is permissionless but pays only the named beneficiary;
                // this keeps pull claims live after the posting facade is retired.
                bondLedger.claim(bondId, _msgSender());
                total += amt;
            }
        }
        require(total > 0, 'Nothing to claim');
        totalBondRefundsClaimed += total;
        emit BondRefundClaimed(workflowId, _msgSender(), total, token);
    }

    /// @notice Claim resolver payout liabilities for one asset. A workflow may
    ///         have bonds in different assets across rounds, so claims are asset-scoped.
    function claimPaymentLedger(uint256 workflowId, address escrowContract, address token) external nonReentrant {
        uint256 total;
        for (uint8 round = 1; round <= 2; round++) {
            bytes32 bondId = _bondId(escrowContract, workflowId, round);
            uint256 amt = bondLedger.getClaimable(bondId, _msgSender());
            if (amt > 0) {
                IBondLedger.BondPosition memory pos = bondLedger.getBond(bondId);
                if (pos.asset != token) continue;
                // Claim is permissionless but pays only the named beneficiary;
                // this keeps pull claims live after the posting facade is retired.
                bondLedger.claim(bondId, _msgSender());
                total += amt;
            }
        }
        require(total > 0, 'Nothing to claim');
        emit PaymentClaimed(workflowId, _msgSender(), total);
    }

    // ============ Internal ============

    function _bondId(address escrowContract, uint256 workflowId, uint8 round) internal pure returns (bytes32) {
        return keccak256(abi.encode(escrowContract, workflowId, round));
    }

    function _bondContext(address escrowContract, uint256 workflowId, uint8 round) internal view returns (bytes32) {
        return keccak256(abi.encode(APPEAL_BOND_CONTEXT_DOMAIN, block.chainid, escrowContract, workflowId, round));
    }

    function _bondTermsHash(
        address escrowContract,
        uint256 workflowId,
        uint8 round,
        address depositor,
        address escalatedBy,
        address asset,
        uint256 principal
    ) internal view returns (bytes32) {
        return keccak256(abi.encode(
            APPEAL_BOND_TERMS_DOMAIN,
            block.chainid,
            address(this),
            escrowContract,
            workflowId,
            round,
            depositor,
            escalatedBy,
            asset,
            principal
        ));
    }

    function _rulingCauseRoot(
        address escrowContract,
        uint256 workflowId,
        uint8 priorRound,
        bool outcomeFlipped
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode("RULING_OUTCOME", escrowContract, workflowId, priorRound, outcomeFlipped));
    }

    function _sortAllocationsByRecipient(IBondLedger.Allocation[] memory allocations) internal pure {
        for (uint256 i = 1; i < allocations.length; i++) {
            IBondLedger.Allocation memory current = allocations[i];
            uint256 j = i;
            while (j > 0 && allocations[j - 1].recipient > current.recipient) {
                allocations[j] = allocations[j - 1];
                j--;
            }
            allocations[j] = current;
        }
    }

    function _eligibleResolvers(
        address escrowContract,
        uint256 workflowId,
        uint8 priorRound
    ) internal view returns (address[] memory resolvers, uint256 count) {
        ResolverRecord[] storage all = disputeResolvers[escrowContract][workflowId];
        resolvers = new address[](all.length);
        for (uint256 i = 0; i < all.length; i++) {
            if (all[i].level == priorRound) {
                resolvers[count] = all[i].resolver;
                count++;
            }
        }
    }
}
