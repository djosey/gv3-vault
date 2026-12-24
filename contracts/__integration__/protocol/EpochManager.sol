// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./EpochController.sol";
import "./interfaces/IPayoutPolicy.sol";
import "./interfaces/IVaultPayoutWeights.sol";

/**
 * @title EpochManager
 * @notice Global manager for security budgets and risk event vaults.
 */
contract EpochManager is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 private constant BPS_DENOMINATOR = 10_000;

    IERC20 public immutable rewardToken;
    EpochController public immutable epochController;
    address public rewardsPool;
    address public riskEventManager;
    address public rankingSubmission;
    address public vaultPayoutWeights;
    address public payoutPolicy;
    string public payoutPolicyId;

    // Vault registry
    address[] public registeredVaults;
    mapping(address => bool) public isVaultRegistered;

    // Payout calculation state
    mapping(uint256 => uint256[] ) public epochEventIds;
    mapping(uint256 => mapping(uint256 => uint256)) public epochShareFactors;
    mapping(uint256 => mapping(uint256 => uint256)) public epochNormalizedEventValues;
    mapping(uint256 => mapping(uint256 => uint256)) public epochEventWeightTotals;
    mapping(uint256 => uint256) public epochTotalShareFactor;
    uint256 public _currentEpochId;

    mapping(uint256 => uint256) public epochRiskPool;
    mapping(uint256 => uint256) public epochOriginRiskPool;
    mapping(uint256 => uint256) public epochPayoutOriginEpoch;
    mapping(uint256 => address) public epochPayoutPolicy;
    mapping(uint256 => string) private epochPayoutPolicyIds;
    mapping(uint256 => bool) public epochRiskPoolPreScaled;
    mapping(uint256 => bool) public riskEventPayoutFinalized;
    mapping(uint256 => mapping(uint256 => bool)) public eventSharesDistributed;
    mapping(uint256 => uint256) public epochRiskPoolDistributed;
    bool public oracleCheckpointRequiredForPayout;

    // ============ Phase 4 C2: per-vault/per-event pull claim (parallel to push) ============
    // enableRiskEventPullClaims freezes each event's eventShare (pool*factor/totalShareFactor,
    // release-scalar pre-scaled, origin-by-reference) in O(E). Vaults then permissionlessly
    // claim eventShare*voteWeight/eventWeightTotal in O(1), replacing the O(V) inner loop of
    // _calculateVaultShare. Enabling an event also marks it eventSharesDistributed so the push
    // distributeVaultShares loop skips it, preventing any double spend across the two paths.
    mapping(uint256 => mapping(uint256 => bool)) public riskEventPullEnabled;        // epoch=>report=>enabled
    mapping(uint256 => mapping(uint256 => uint256)) public riskEventPullShare;        // frozen eventShare
    mapping(uint256 => mapping(uint256 => uint256)) public riskEventPullWeightTotal;  // frozen eventWeightTotal
    mapping(uint256 => mapping(uint256 => uint256)) public riskEventPullWeightingEpoch; // frozen vote-weight epoch
    mapping(uint256 => mapping(uint256 => mapping(address => bool))) public riskEventPullClaimed;
    // VULN-087: cumulative claimed amount per (epoch, event). voteWeight is read live at
    // claim against a frozen eventWeightTotal, so without a conservation cap an inflated
    // live weight could over-draw the commingled balance beyond the frozen eventShare.
    mapping(uint256 => mapping(uint256 => uint256)) public riskEventPullClaimedTotal;

    // Forward-only halt for unreleased risk payout tranches (keyed by origin epoch stream).
    uint256 private constant RISK_PAYOUT_STREAM_MAX_TRANCHES = 4;
    mapping(uint256 => bool) public riskPayoutStreamHalted;
    mapping(uint256 => uint256) public riskPayoutStreamHaltFromEpoch;
    mapping(uint256 => uint256) public riskPayoutStreamRecoverable;
    mapping(uint256 => uint256) public riskEventPayoutOriginEpoch;
    mapping(uint256 => uint256) public riskPayoutStreamOriginPoolAmount;

    // Oracle metrics storage
    struct OracleMetrics {
        uint256 newlyActiveVulnerabilitiesCount;
    }
    mapping(uint256 => OracleMetrics) public oracleEpochMetrics;
    mapping(uint256 => uint256) public oracleEpochMetricsRevision;

    event VaultRegistered(address indexed vault);
    event RewardsPoolSet(address indexed rewardsPool);
    event RiskEventManagerSet(address indexed riskEventManager);
    event RiskEventPayoutFunded(uint256 indexed epochId, uint256 amount);
    event RiskEventPayoutFinalized(uint256 indexed epochId, uint256 totalPaid);
    event RiskEventPoolRolled(uint256 indexed fromEpoch, uint256 indexed toEpoch, uint256 amount);
    event OracleMetricsSubmitted(uint256 indexed epochId, uint256 newlyActiveVulnerabilitiesCount);
    event OracleEpochMetricsSuperseded(
        uint256 indexed epochId,
        uint256 indexed revision,
        uint256 previousNewlyActiveVulnerabilitiesCount,
        uint256 newNewlyActiveVulnerabilitiesCount
    );
    event RankingSubmissionSet(address indexed rankingSubmission);
    event VaultPayoutWeightsSet(address indexed vaultPayoutWeights);
    event OracleCheckpointRequirementUpdated(bool enabled);
    event RiskEventPullClaimsEnabled(uint256 indexed epochId, uint256 indexed reportId, uint256 eventShare, uint256 eventWeightTotal);
    event RiskEventShareClaimed(uint256 indexed epochId, uint256 indexed reportId, address indexed vault, uint256 amount);
    event RiskPayoutStreamHalted(uint256 indexed originEpochId, uint256 indexed reportId, uint256 haltFromEpoch);
    event RiskPayoutStreamSwept(uint256 indexed originEpochId, uint256 amount);

    constructor(address _epochController, address _rewardToken) Ownable() {
        epochController = EpochController(_epochController);
        rewardToken = IERC20(_rewardToken);
        payoutPolicy = address(0);
        payoutPolicyId = "";
    }

    modifier onlyRiskEventManager() {
        require(msg.sender == riskEventManager, "EpochManager: only risk event manager");
        _;
    }

    modifier onlyRewardsPool() {
        require(msg.sender == rewardsPool, "EpochManager: only rewards pool");
        _;
    }

    modifier onlyAuthorizedRelayer() {
        require(msg.sender == epochController.authorizedRelayer(), "EpochManager: only authorized relayer");
        _;
    }

    function setRewardsPool(address _rewardsPool) external onlyOwner {
        rewardsPool = _rewardsPool;
        emit RewardsPoolSet(_rewardsPool);
    }

    function setRiskEventManager(address _riskEventManager) external onlyOwner {
        riskEventManager = _riskEventManager;
        emit RiskEventManagerSet(_riskEventManager);
    }

    function setRankingSubmission(address _rankingSubmission) external onlyOwner {
        rankingSubmission = _rankingSubmission;
        emit RankingSubmissionSet(_rankingSubmission);
    }

    function setVaultPayoutWeights(address _vaultPayoutWeights) external onlyOwner {
        require(_vaultPayoutWeights != address(0), "EpochManager: invalid vault payout weights");
        vaultPayoutWeights = _vaultPayoutWeights;
        emit VaultPayoutWeightsSet(_vaultPayoutWeights);
    }

    function setPayoutPolicy(address _payoutPolicy, string calldata _payoutPolicyId) external onlyOwner {
        require(_payoutPolicy != address(0), "EpochManager: invalid payout policy");
        require(bytes(_payoutPolicyId).length > 0, "EpochManager: empty payout policy id");
        payoutPolicy = _payoutPolicy;
        payoutPolicyId = _payoutPolicyId;
    }

    function setOracleCheckpointRequiredForPayout(bool enabled) external onlyOwner {
        oracleCheckpointRequiredForPayout = enabled;
        emit OracleCheckpointRequirementUpdated(enabled);
    }

    function getPayoutVaults() external view returns (address[] memory) {
        return _getPayoutVaults();
    }

    function registerVault(address vault) external onlyOwner {
        require(!isVaultRegistered[vault], "EpochManager: already registered");
        registeredVaults.push(vault);
        isVaultRegistered[vault] = true;
        emit VaultRegistered(vault);
    }

    /**
     * @notice Called by the authorized relayer to submit oracle metrics for an epoch.
     */
    function submitOracleMetrics(uint256 epochId, uint256 _newlyActiveVulnerabilitiesCount) external onlyAuthorizedRelayer {
        OracleMetrics memory previousMetrics = oracleEpochMetrics[epochId];
        uint256 nextRevision = oracleEpochMetricsRevision[epochId] + 1;
        if (oracleEpochMetricsRevision[epochId] != 0) {
            emit OracleEpochMetricsSuperseded(
                epochId,
                nextRevision,
                previousMetrics.newlyActiveVulnerabilitiesCount,
                _newlyActiveVulnerabilitiesCount
            );
        }
        oracleEpochMetrics[epochId] = OracleMetrics({
            newlyActiveVulnerabilitiesCount: _newlyActiveVulnerabilitiesCount
        });
        oracleEpochMetricsRevision[epochId] = nextRevision;
        emit OracleMetricsSubmitted(epochId, _newlyActiveVulnerabilitiesCount);
    }

    /**
     * @notice Called by RewardsPool to fund the epoch risk payout pool.
     */
    function notifyRiskEventPayout(uint256 epochId, uint256 amount) external onlyRewardsPool {
        require(amount > 0, "EpochManager: amount must be > 0");
        epochRiskPool[epochId] += amount;
        epochRiskPoolPreScaled[epochId] = false;
        if (epochPayoutOriginEpoch[epochId] == 0) {
            riskPayoutStreamOriginPoolAmount[epochId] += amount;
            if (riskEventManager != address(0)) {
                uint256[] memory reportIds = IRiskEventManager(riskEventManager).getEpochEventIds(epochId);
                for (uint256 i = 0; i < reportIds.length; i++) {
                    riskEventPayoutOriginEpoch[reportIds[i]] = epochId;
                }
            }
        }
        emit RiskEventPayoutFunded(epochId, amount);
    }

    /**
     * @notice Called by VaultStaking to pay rewards to users.
     */
    function payReward(address user, uint256 amount) external {
        require(isVaultRegistered[msg.sender], "EpochManager: only registered vaults");
        // Pull from the calling vault to avoid draining EpochManager funds.
        rewardToken.safeTransferFrom(msg.sender, user, amount);
    }

    function getEpochRiskPool(uint256 epochId) external view returns (uint256) {
        return epochRiskPool[epochId];
    }

    /**
     * @notice Halt unreleased tranches for a risk event stream. The current open tranche epoch
     *         may still distribute and finalize; all later tranche epochs are blocked.
     */
    function haltRiskEventPayout(uint256 reportId) external onlyOwner {
        require(riskEventManager != address(0), "EpochManager: risk event manager not set");
        _haltRiskPayoutStream(_resolveOriginEpochForReport(reportId), reportId);
    }

    /**
     * @notice Halt unreleased tranches for a payout stream keyed by its origin epoch.
     */
    function haltRiskPayoutStream(uint256 originEpochId) external onlyOwner {
        _haltRiskPayoutStream(originEpochId, type(uint256).max);
    }

    /**
     * @notice Return recoverable tokens from a halted stream back to the rewards pool.
     */
    function sweepHaltedRiskPayoutStream(uint256 originEpochId) external onlyOwner {
        require(riskPayoutStreamHalted[originEpochId], "EpochManager: stream not halted");
        uint256 amount = riskPayoutStreamRecoverable[originEpochId];
        require(amount > 0, "EpochManager: nothing to sweep");
        require(rewardsPool != address(0), "EpochManager: rewards pool not set");
        riskPayoutStreamRecoverable[originEpochId] = 0;
        rewardToken.safeTransfer(rewardsPool, amount);
        emit RiskPayoutStreamSwept(originEpochId, amount);
    }

    function resolveRiskPayoutStreamOrigin(uint256 reportId) external view returns (uint256 originEpochId) {
        return _resolveOriginEpochForReport(reportId);
    }

    function getEpochPayoutPolicyId(uint256 epochId) external view returns (string memory) {
        return epochPayoutPolicyIds[epochId];
    }

    function getEventShareFactor(uint256 epochId, uint256 reportId) external view returns (uint256) {
        if (payoutPolicy != address(0)) {
            return IPayoutPolicy(payoutPolicy).getEventShareFactor(address(this), epochId, reportId);
        }
        return 0;
    }

    function getNormalizedEventValue(uint256 epochId, uint256 reportId) external view returns (uint256) {
        if (riskEventManager == address(0) || rankingSubmission == address(0)) {
            return 0;
        }
        if (payoutPolicy == address(0)) {
            return 0;
        }
        return IPayoutPolicy(payoutPolicy).getNormalizedEventValue(address(this), epochId, reportId);
    }

    function getEventWeightTotal(uint256 epochId, uint256 reportId) external view returns (uint256) {
        if (rankingSubmission == address(0) || vaultPayoutWeights == address(0)) {
            return 0;
        }
        return _getEventWeightTotal(epochId, reportId);
    }

    function finalizeRiskEventPayout(uint256 epochId) external {
        require(!riskEventPayoutFinalized[epochId], "EpochManager: already finalized");
        require(riskEventManager != address(0), "EpochManager: risk event manager not set");
        require(rankingSubmission != address(0), "EpochManager: ranking submission not set");

        IRiskEventManager rem = IRiskEventManager(riskEventManager);
        (uint256 total, uint256 resolved, uint256 accepted) = rem.getEpochEventCounts(epochId);
        require(total == resolved, "EpochManager: events unresolved");

        uint256 pool = epochRiskPool[epochId];
        if (pool == 0) {
            riskEventPayoutFinalized[epochId] = true;
            emit RiskEventPayoutFinalized(epochId, 0);
            return;
        }

        uint256 preScaledDefEpoch = _payoutEpoch(epochId);
        if (epochRiskPoolPreScaled[epochId] && epochEventIds[preScaledDefEpoch].length > 0 && epochTotalShareFactor[preScaledDefEpoch] > 0) {
            _requireOracleCoverage(epochId);
            return;
        }

        if (epochPayoutOriginEpoch[epochId] == 0) {
            epochPayoutOriginEpoch[epochId] = epochId;
            epochOriginRiskPool[epochId] = pool;
            riskPayoutStreamOriginPoolAmount[epochId] = pool;
            epochPayoutPolicy[epochId] = payoutPolicy;
            epochPayoutPolicyIds[epochId] = payoutPolicyId;
            uint256[] memory reportIds = rem.getEpochEventIds(epochId);
            for (uint256 i = 0; i < reportIds.length; i++) {
                riskEventPayoutOriginEpoch[reportIds[i]] = epochId;
            }
        }

        if (accepted == 0) {
            epochRiskPool[epochId] = 0;
            epochRiskPool[epochId + 1] += pool;
            epochPayoutOriginEpoch[epochId + 1] = epochPayoutOriginEpoch[epochId];
            epochOriginRiskPool[epochId + 1] = epochOriginRiskPool[epochId];
            epochPayoutPolicy[epochId + 1] = epochPayoutPolicy[epochId];
            epochPayoutPolicyIds[epochId + 1] = epochPayoutPolicyIds[epochId];
            epochRiskPoolPreScaled[epochId + 1] = epochRiskPoolPreScaled[epochId];
            riskEventPayoutFinalized[epochId] = true;
            emit RiskEventPoolRolled(epochId, epochId + 1, pool);
            return;
        }

        _requireOracleCoverage(epochId);
        require(vaultPayoutWeights != address(0), "EpochManager: vault payout weights not set");
        _preparePayoutData(epochId);

        require(epochTotalShareFactor[epochId] > 0, "EpochManager: no payout factors");
    }

    function _preparePayoutData(uint256 epochId) internal {
        _currentEpochId = epochId; // Set the current epoch ID
        IRiskEventManager rem = IRiskEventManager(riskEventManager);
        uint256[] memory currentEventIds = rem.getEpochEventIds(epochId);
        epochEventIds[epochId] = currentEventIds;

        uint256 totalShareFactor = 0;
        for (uint256 i = 0; i < currentEventIds.length; i++) {
            uint256 reportId = currentEventIds[i];
            (
                ,
                ,
                ,
                ,
                bool isResolved,
                bool isAccepted,
                uint256 costUsd
            ) = rem.getEvent(reportId);
            if (!isResolved || !isAccepted || costUsd == 0) {
                epochShareFactors[epochId][reportId] = 0;
                epochNormalizedEventValues[epochId][reportId] = 0;
                epochEventWeightTotals[epochId][reportId] = 0;
                continue;
            }
            uint256 eventValue = payoutPolicy == address(0)
                ? 0
                : IPayoutPolicy(payoutPolicy).getNormalizedEventValue(address(this), epochId, reportId);
            uint256 eventWeightTotal = _getEventWeightTotal(epochId, reportId);
            uint256 factor = payoutPolicy == address(0)
                ? 0
                : IPayoutPolicy(payoutPolicy).getEventShareFactor(address(this), epochId, reportId);
            epochShareFactors[epochId][reportId] = factor;
            epochNormalizedEventValues[epochId][reportId] = eventValue;
            epochEventWeightTotals[epochId][reportId] = eventWeightTotal;
            riskEventPayoutOriginEpoch[reportId] = epochPayoutOriginEpoch[epochId] == 0
                ? epochId
                : epochPayoutOriginEpoch[epochId];
            totalShareFactor += factor;
        }
        epochTotalShareFactor[epochId] = totalShareFactor;
    }

    function distributeVaultShares(uint256 epochId, uint256 startIndex, uint256 endIndex)
        external
        onlyOwner
        nonReentrant
        returns (uint256 paidThisBatch)
    {
        require(!riskEventPayoutFinalized[epochId], "EpochManager: payout finalized");
        require(riskEventManager != address(0), "EpochManager: risk event manager not set");
        require(rankingSubmission != address(0), "EpochManager: ranking submission not set");
        require(vaultPayoutWeights != address(0), "EpochManager: vault payout weights not set");
        uint256 defEpoch = _payoutEpoch(epochId);
        require(epochTotalShareFactor[defEpoch] > 0, "EpochManager: no payout factors");
        _requireOracleCoverage(epochId);

        uint256 pool = epochRiskPool[epochId];
        require(pool > 0, "EpochManager: empty pool");
        _requireStreamTrancheAllowed(epochId);

        uint256[] memory currentEventIds = epochEventIds[defEpoch];
        require(endIndex <= currentEventIds.length, "EpochManager: endIndex out of bounds");

        paidThisBatch = 0;
        uint256 totalShareFactor = epochTotalShareFactor[defEpoch];

        for (uint256 i = startIndex; i < endIndex; i++) {
            uint256 reportId = currentEventIds[i];
            if (eventSharesDistributed[epochId][reportId]) {
                continue;
            }
            uint256 factor = epochShareFactors[defEpoch][reportId];
            uint256 eventWeightTotal = epochEventWeightTotals[defEpoch][reportId];

            if (factor == 0 || eventWeightTotal == 0) {
                continue;
            }
            uint256 eventShare = (pool * factor) / totalShareFactor;
            address streamPayoutPolicy = epochPayoutPolicy[epochId] == address(0) ? payoutPolicy : epochPayoutPolicy[epochId];
            if (!epochRiskPoolPreScaled[epochId]) {
                uint256 releaseScalarBps = streamPayoutPolicy == address(0)
                    ? BPS_DENOMINATOR
                    : IPayoutPolicy(streamPayoutPolicy).getReleaseScalarBps(address(this), epochId, epochId, reportId);
                if (releaseScalarBps == 0) {
                    continue;
                }
                eventShare = (eventShare * releaseScalarBps) / BPS_DENOMINATOR;
                if (eventShare == 0) {
                    continue;
                }
            }
            eventSharesDistributed[epochId][reportId] = true;
            uint256 paidForEvent = _calculateVaultShare(epochId, reportId, eventShare, eventWeightTotal);
            paidThisBatch += paidForEvent;
            epochRiskPoolDistributed[epochId] += paidForEvent;
        }
        return paidThisBatch;
    }

    /**
     * @notice Phase 4 C2: enable per-vault pull claims for a batch of an epoch's risk events.
     * @dev Freezes each event's eventShare using the exact same factor / release-scalar /
     *      origin-by-reference math as distributeVaultShares, but pays no one. Marks each
     *      enabled event eventSharesDistributed so the push loop skips it (no double spend).
     *      O(E) over the batch; the O(V) inner loop is removed in favor of self-service claims.
     */
    function enableRiskEventPullClaims(uint256 epochId, uint256 startIndex, uint256 endIndex)
        external
        onlyOwner
    {
        require(!riskEventPayoutFinalized[epochId], "EpochManager: payout finalized");
        // VULN-088b: mirror proportional pull — freeze risk shares only once the settlement FSM
        // reaches Claimable, so late queue settlement cannot inflate live vote weights against a
        // frozen eventWeightTotal.
        require(
            epochController.epochPhase(epochId) == EpochController.EpochPhase.Claimable,
            "EpochManager: epoch not claimable"
        );
        require(riskEventManager != address(0), "EpochManager: risk event manager not set");
        require(rankingSubmission != address(0), "EpochManager: ranking submission not set");
        require(vaultPayoutWeights != address(0), "EpochManager: vault payout weights not set");
        uint256 defEpoch = _payoutEpoch(epochId);
        require(epochTotalShareFactor[defEpoch] > 0, "EpochManager: no payout factors");
        _requireOracleCoverage(epochId);

        uint256 pool = epochRiskPool[epochId];
        require(pool > 0, "EpochManager: empty pool");
        _requireStreamTrancheAllowed(epochId);

        uint256[] memory currentEventIds = epochEventIds[defEpoch];
        require(endIndex <= currentEventIds.length, "EpochManager: endIndex out of bounds");

        uint256 totalShareFactor = epochTotalShareFactor[defEpoch];
        uint256 weightingEpochId = epochRiskPoolPreScaled[epochId] && epochPayoutOriginEpoch[epochId] != 0
            ? epochPayoutOriginEpoch[epochId]
            : epochId;

        for (uint256 i = startIndex; i < endIndex; i++) {
            uint256 reportId = currentEventIds[i];
            if (eventSharesDistributed[epochId][reportId]) {
                continue;
            }
            uint256 factor = epochShareFactors[defEpoch][reportId];
            uint256 eventWeightTotal = epochEventWeightTotals[defEpoch][reportId];
            if (factor == 0 || eventWeightTotal == 0) {
                continue;
            }
            uint256 eventShare = (pool * factor) / totalShareFactor;
            address streamPayoutPolicy = epochPayoutPolicy[epochId] == address(0) ? payoutPolicy : epochPayoutPolicy[epochId];
            if (!epochRiskPoolPreScaled[epochId]) {
                uint256 releaseScalarBps = streamPayoutPolicy == address(0)
                    ? BPS_DENOMINATOR
                    : IPayoutPolicy(streamPayoutPolicy).getReleaseScalarBps(address(this), epochId, epochId, reportId);
                if (releaseScalarBps == 0) {
                    continue;
                }
                eventShare = (eventShare * releaseScalarBps) / BPS_DENOMINATOR;
                if (eventShare == 0) {
                    continue;
                }
            }

            // Reserve the event for the pull path so the push loop won't also pay it.
            eventSharesDistributed[epochId][reportId] = true;
            riskEventPullEnabled[epochId][reportId] = true;
            riskEventPullShare[epochId][reportId] = eventShare;
            riskEventPullWeightTotal[epochId][reportId] = eventWeightTotal;
            riskEventPullWeightingEpoch[epochId][reportId] = weightingEpochId;
            emit RiskEventPullClaimsEnabled(epochId, reportId, eventShare, eventWeightTotal);
        }
    }

    /**
     * @notice Phase 4 C2: permissionlessly claim a vault's share of a single risk event.
     * @dev share = frozenEventShare * voteWeight_v / eventWeightTotal. Idempotent per
     *      (epoch, event, vault). Anyone may trigger the claim for any vault.
     */
    function claimRiskEventShare(uint256 epochId, uint256 reportId, address vault)
        external
        nonReentrant
        returns (uint256 vaultShare)
    {
        require(riskEventPullEnabled[epochId][reportId], "EpochManager: pull not enabled");
        _requireStreamTrancheAllowed(epochId);
        // VULN-072: once the epoch's payout is finalized the pool is zeroed and rolled;
        // late pull claims must not draw against a finalized epoch (mirrors the push guard).
        require(!riskEventPayoutFinalized[epochId], "EpochManager: payout finalized");
        require(
            epochController.epochPhase(epochId) == EpochController.EpochPhase.Claimable,
            "EpochManager: epoch not claimable"
        );
        require(!riskEventPullClaimed[epochId][reportId][vault], "EpochManager: already claimed");

        // VULN-085: only the vault or its owner may trigger the claim (no third-party grief).
        require(
            msg.sender == vault || msg.sender == Ownable(vault).owner(),
            "EpochManager: not vault or owner"
        );

        uint256 eventWeightTotal = riskEventPullWeightTotal[epochId][reportId];
        require(eventWeightTotal > 0, "EpochManager: no event weight");

        uint256 weightingEpochId = riskEventPullWeightingEpoch[epochId][reportId];
        uint256 voteWeight = IVaultPayoutWeights(vaultPayoutWeights).getVaultVoteWeight(
            address(this),
            weightingEpochId,
            reportId,
            vault
        );
        require(voteWeight > 0, "EpochManager: vault has no vote weight");

        vaultShare = (riskEventPullShare[epochId][reportId] * voteWeight) / eventWeightTotal;

        // VULN-087: cap cumulative claims to the frozen per-event share. Mirrors the
        // VULN-071 pot cap on RewardsPool.claimProportionalReward; defends against a live
        // voteWeight that exceeds the frozen eventWeightTotal over-drawing the pool.
        require(
            riskEventPullClaimedTotal[epochId][reportId] + vaultShare <= riskEventPullShare[epochId][reportId],
            "EpochManager: exceeds event share"
        );

        // Mark claimed before external interactions (reentrancy + double-pay guard).
        riskEventPullClaimed[epochId][reportId][vault] = true;
        if (vaultShare > 0) {
            riskEventPullClaimedTotal[epochId][reportId] += vaultShare;
            epochRiskPoolDistributed[epochId] += vaultShare;
            // VULN-081: attribute the credited reserve to the claim's own epoch, not the
            // stale module-level _currentEpochId from the last prepared push payout.
            _transferAndCallVault(epochId, vault, vaultShare);
        }

        emit RiskEventShareClaimed(epochId, reportId, vault, vaultShare);
    }

    function finalizeEpoch(uint256 epochId, uint256 totalPaid) external onlyOwner {
        require(!riskEventPayoutFinalized[epochId], "EpochManager: already finalized");
        require(totalPaid == epochRiskPoolDistributed[epochId], "EpochManager: totalPaid mismatch");
        uint256 pool = epochRiskPool[epochId];
        riskEventPayoutFinalized[epochId] = true;
        epochRiskPool[epochId] = 0;

        uint256 originEpochId = epochPayoutOriginEpoch[epochId];
        uint256 originPool = epochOriginRiskPool[epochId];
        if (originEpochId == 0) {
            originEpochId = epochId;
        }
        if (originPool == 0) {
            originPool = pool;
        }

        uint256 defEpoch = _payoutEpoch(epochId);
        address streamPayoutPolicy = epochPayoutPolicy[epochId] == address(0) ? payoutPolicy : epochPayoutPolicy[epochId];
        if (streamPayoutPolicy != address(0) && epochEventIds[defEpoch].length > 0) {
            uint256 nextEpochId = epochId + 1;
            uint256 nextReleaseScalarBps = IPayoutPolicy(streamPayoutPolicy).getReleaseScalarBps(
                address(this),
                originEpochId,
                nextEpochId,
                epochEventIds[defEpoch][0]
            );
            if (nextReleaseScalarBps > 0) {
                uint256 nextTrancheAmount = (originPool * nextReleaseScalarBps) / BPS_DENOMINATOR;
                if (nextTrancheAmount > 0) {
                    if (_streamTrancheAllowed(originEpochId, nextEpochId)) {
                        // Roll only the per-tranche metadata. The event-definition data
                        // (event ids, factors, normalized values, weight totals, total share factor)
                        // stays at the origin epoch and is read by reference via _payoutEpoch — no O(E) copy.
                        epochRiskPool[nextEpochId] += nextTrancheAmount;
                        epochPayoutOriginEpoch[nextEpochId] = originEpochId;
                        epochOriginRiskPool[nextEpochId] = originPool;
                        epochPayoutPolicy[nextEpochId] = streamPayoutPolicy;
                        epochPayoutPolicyIds[nextEpochId] = epochPayoutPolicyIds[epochId];
                        epochRiskPoolPreScaled[nextEpochId] = true;
                        emit RiskEventPoolRolled(epochId, nextEpochId, nextTrancheAmount);
                    }
                }
            }
        }
        emit RiskEventPayoutFinalized(epochId, totalPaid);
    }

    function _requireOracleCoverage(uint256 epochId) internal view {
        if (!oracleCheckpointRequiredForPayout) {
            return;
        }
        (, , , bool allSubmitted, ) = getOraclePayoutStatus(epochId);
        require(allSubmitted, "EpochManager: oracle checkpoints incomplete");
    }

    function getOraclePayoutStatus(uint256 epochId) public view returns (
        uint256 totalVaults,
        uint256 submittedVaults,
        uint256 newlyImpactedVaults,
        bool allSubmitted,
        bool checkpointRequired
    ) {
        checkpointRequired = oracleCheckpointRequiredForPayout;
        address[] memory payoutVaults = _getPayoutVaults();
        totalVaults = payoutVaults.length;

        for (uint256 i = 0; i < payoutVaults.length; i++) {
            address vault = payoutVaults[i];
            if (!epochController.hasOracleCheckpoint(epochId, vault)) {
                continue;
            }
            submittedVaults++;
            EpochController.OracleCheckpoint memory checkpoint = epochController.getOracleCheckpoint(epochId, vault);
            if (checkpoint.newlyActiveVulnerabilitiesCount > 0) {
                newlyImpactedVaults++;
            }
        }

        allSubmitted = totalVaults == 0 ? true : submittedVaults == totalVaults;
    }

    function getRiskPayoutReadiness(uint256 epochId) external view returns (
        uint256 totalEvents,
        uint256 resolvedEvents,
        uint256 acceptedEvents,
        uint256 pool,
        bool allOracleCheckpointsSubmitted,
        bool checkpointRequired,
        bool canFinalize
    ) {
        pool = epochRiskPool[epochId];
        checkpointRequired = oracleCheckpointRequiredForPayout;

        if (riskEventManager == address(0) || rankingSubmission == address(0) || vaultPayoutWeights == address(0)) {
            return (0, 0, 0, pool, false, checkpointRequired, false);
        }

        IRiskEventManager rem = IRiskEventManager(riskEventManager);
        (totalEvents, resolvedEvents, acceptedEvents) = rem.getEpochEventCounts(epochId);
        (, , , allOracleCheckpointsSubmitted, ) = getOraclePayoutStatus(epochId);
        bool oracleReady = !checkpointRequired || allOracleCheckpointsSubmitted;
        canFinalize = pool > 0 && totalEvents == resolvedEvents && acceptedEvents > 0 && oracleReady;
    }

    function _haltRiskPayoutStream(uint256 originEpochId, uint256 reportId) internal {
        require(
            riskPayoutStreamOriginPoolAmount[originEpochId] > 0
                || epochPayoutOriginEpoch[originEpochId] == originEpochId
                || epochRiskPool[originEpochId] > 0,
            "EpochManager: unknown payout stream"
        );
        require(!riskPayoutStreamHalted[originEpochId], "EpochManager: already halted");
        uint256 currentOpen = _currentOpenTrancheEpoch(originEpochId);
        require(currentOpen != type(uint256).max, "EpochManager: stream complete");

        uint256 haltFrom = currentOpen + 1;
        riskPayoutStreamHalted[originEpochId] = true;
        riskPayoutStreamHaltFromEpoch[originEpochId] = haltFrom;

        _accumulateRemainingRecoverable(originEpochId, haltFrom, reportId);

        emit RiskPayoutStreamHalted(originEpochId, reportId, haltFrom);
    }

    function _accumulateRemainingRecoverable(uint256 originEpochId, uint256 haltFrom, uint256 streamReportId) internal {
        uint256 originPool = riskPayoutStreamOriginPoolAmount[originEpochId];
        if (originPool == 0) {
            originPool = epochOriginRiskPool[originEpochId];
        }
        if (originPool == 0) {
            originPool = epochRiskPool[originEpochId];
        }
        address streamPayoutPolicy = epochPayoutPolicy[originEpochId];
        if (streamPayoutPolicy == address(0)) {
            streamPayoutPolicy = payoutPolicy;
        }

        for (uint256 epochId = haltFrom; epochId < originEpochId + RISK_PAYOUT_STREAM_MAX_TRANCHES; epochId++) {
            if (riskEventPayoutFinalized[epochId]) {
                continue;
            }
            uint256 rolled = epochRiskPool[epochId];
            if (rolled > 0) {
                riskPayoutStreamRecoverable[originEpochId] += rolled;
                epochRiskPool[epochId] = 0;
                continue;
            }
            if (originPool == 0 || streamPayoutPolicy == address(0)) {
                continue;
            }
            uint256 releaseScalarBps = IPayoutPolicy(streamPayoutPolicy).getReleaseScalarBps(
                address(this),
                originEpochId,
                epochId,
                streamReportId
            );
            if (releaseScalarBps > 0) {
                riskPayoutStreamRecoverable[originEpochId] += (originPool * releaseScalarBps) / BPS_DENOMINATOR;
            }
        }
    }

    function _resolveOriginEpoch(uint256 epochId) internal view returns (uint256 originEpochId) {
        originEpochId = epochPayoutOriginEpoch[epochId];
        if (originEpochId == 0) {
            originEpochId = epochId;
        }
    }

    function _resolveOriginEpochForReport(uint256 reportId) internal view returns (uint256 originEpochId) {
        originEpochId = riskEventPayoutOriginEpoch[reportId];
        if (originEpochId != 0) {
            return originEpochId;
        }

        IRiskEventManager rem = IRiskEventManager(riskEventManager);
        (, uint256 eventEpochId, , , , , ) = rem.getEvent(reportId);

        originEpochId = epochPayoutOriginEpoch[eventEpochId];
        if (originEpochId != 0) {
            return originEpochId;
        }

        for (uint256 offset = 0; offset < 8; offset++) {
            if (eventEpochId >= offset) {
                uint256 candidate = eventEpochId - offset;
                if (riskPayoutStreamOriginPoolAmount[candidate] > 0) {
                    return candidate;
                }
                if (epochPayoutOriginEpoch[candidate] == candidate) {
                    return candidate;
                }
            }
        }

        for (uint256 offset = 1; offset < 8; offset++) {
            uint256 candidate = eventEpochId + offset;
            if (riskPayoutStreamOriginPoolAmount[candidate] > 0) {
                return candidate;
            }
            if (epochPayoutOriginEpoch[candidate] == candidate) {
                return candidate;
            }
        }

        revert("EpochManager: unknown payout stream");
    }

    function _currentOpenTrancheEpoch(uint256 originEpochId) internal view returns (uint256) {
        for (uint256 i = 0; i < RISK_PAYOUT_STREAM_MAX_TRANCHES; i++) {
            uint256 epochId = originEpochId + i;
            if (!riskEventPayoutFinalized[epochId]) {
                return epochId;
            }
        }
        return type(uint256).max;
    }

    function _streamTrancheAllowed(uint256 originEpochId, uint256 payoutEpochId) internal view returns (bool) {
        if (!riskPayoutStreamHalted[originEpochId]) {
            return true;
        }
        return payoutEpochId < riskPayoutStreamHaltFromEpoch[originEpochId];
    }

    function _requireStreamTrancheAllowed(uint256 epochId) internal view {
        require(_streamTrancheAllowed(_resolveOriginEpoch(epochId), epochId), "EpochManager: stream halted");
    }

    /**
     * @notice Resolve an epoch to the origin epoch that physically stores its event-definition data.
     * @dev Streaming tranches redirect to their payout origin; non-streaming epochs resolve to themselves.
     */
    function _payoutEpoch(uint256 epochId) internal view returns (uint256) {
        uint256 origin = epochPayoutOriginEpoch[epochId];
        return origin == 0 ? epochId : origin;
    }

    function _getEventWeightTotal(uint256 epochId, uint256 reportId) internal view returns (uint256) {
        if (rankingSubmission == address(0) || vaultPayoutWeights == address(0)) {
            return 0;
        }
        return IVaultPayoutWeights(vaultPayoutWeights).getEventWeightTotal(address(this), epochId, reportId);
    }

    function _getPayoutVaults() internal view returns (address[] memory) {
        address[] memory vaults = epochController.getRegisteredVaults();
        if (vaults.length > 0) {
            return vaults;
        }
        return registeredVaults;
    }

    function _calculateVaultShare(
        uint256 epochId,
        uint256 reportId,
        uint256 eventShare,
        uint256 eventWeightTotal
    ) internal returns (uint256 paidForEventShare) {
        paidForEventShare = 0; // Initialize a new variable to track payments for this event share
        uint256 weightingEpochId = epochRiskPoolPreScaled[epochId] && epochPayoutOriginEpoch[epochId] != 0
            ? epochPayoutOriginEpoch[epochId]
            : epochId;
        address[] memory payoutVaults = _getPayoutVaults();
        IVaultPayoutWeights weights = IVaultPayoutWeights(vaultPayoutWeights);
        for (uint256 v = 0; v < payoutVaults.length; v++) {
            address vault = payoutVaults[v];
            uint256 voteWeight = weights.getVaultVoteWeight(address(this), weightingEpochId, reportId, vault);
            if (voteWeight == 0) {
                continue;
            }
            uint256 vaultShare = (eventShare * voteWeight) / eventWeightTotal;
            if (vaultShare == 0) {
                continue;
            }
            _transferAndCallVault(epochId, vault, vaultShare);
            paidForEventShare += vaultShare; // Accumulate the paid amount
        }
        return paidForEventShare;
    }

    function _transferAndCallVault(uint256 epochId, address vault, uint256 vaultShare) internal returns (bool success) {
        rewardToken.safeTransfer(vault, vaultShare);
        (bool credited, ) = vault.call(
            abi.encodeWithSignature("onRewardsReceived(uint256,uint256)", epochId, vaultShare)
        );
        if (!credited) {
            (success, ) = vault.call(
                abi.encodeWithSignature("receivePayout(uint256)", vaultShare)
            );
            if (success) {
                // Optional hook; ignore failure for non-staking vaults
            }
        }
        return true; // Indicate success of transfer and call attempt
    }

}

interface IRiskEventManager {
    function getEpochEventIds(uint256 epochId) external view returns (uint256[] memory);
    function getEvent(uint256 reportId) external view returns (
        uint256 epochId,
        uint256 projectId,
        address reporter,
        address vault,
        bool resolved,
        bool accepted,
        uint256 costUsd
    );
    function getEventVoters(uint256 reportId) external view returns (address[] memory);
    function getEventVote(uint256 reportId, address vault) external view returns (uint16 riskPct, uint8 stars, bool submitted);
    function getEpochEventCounts(uint256 epochId) external view returns (uint256 total, uint256 resolved, uint256 accepted);
}