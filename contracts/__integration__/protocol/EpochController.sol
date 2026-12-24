// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/IVault.sol";
import "./interfaces/IRankingEpochHook.sol";
import "./interfaces/IEpochController.sol";
import "./RewardsPool.sol";

/**
 * @title EpochController
 * @notice Global epoch manager for all vaults (UC-03, UC-05)
 * @dev Manages a single global epoch clock that all vaults synchronize to
 */
contract EpochController is Ownable, IEpochController {
    // Global epoch state
    uint256 public currentEpochId;
    mapping(uint256 => GlobalEpoch) public epochs;
    
    // Registered vaults (EC-01)
    address[] public registeredVaults;
    mapping(address => bool) public isRegistered;
    
    // T1: Track when vaults were registered to block mid-epoch registrations from rewards
    mapping(address => uint256) public vaultRegistrationEpoch; // vault => epochId when registered
    
    // Authorized factory for auto-registration
    address public authorizedFactory;
    
    // T2: Reference to RewardsPool for auto-distribution
    address public rewardsPool;

    // Authorized relayer for atomic epoch transitions
    address public authorizedRelayer;

    // Optional ranking submission hook
    address public rankingSubmission;
    uint256 public lastRankingSyncedEpoch;
    
    // Policy flags
    bool public transitionsPaused; // FR-10: Pause epoch transitions globally
    bool public permissionlessClose; // FR-01: Anyone can close epoch
    bool public useCallTimeForSnapshot; // FR-03: Snapshot timing policy

    /// @inheritdoc IEpochController
    function owner() public view override(Ownable, IEpochController) returns (address) {
        return Ownable.owner();
    }

    // ============ Phase 3 (3c): settlement-phase FSM ============
    // Additive lifecycle substrate layered on top of isActive/isClosed. Default
    // configuration (settlementWindowDuration == 0) is non-breaking: nothing consumes
    // these views/transitions yet; Phase 4 freezes accumulators at window close and
    // opens pull-based claims off this substrate.
    enum EpochPhase { None, Active, Closed, SettlementWindow, Finalized, Claimable }

    mapping(uint256 => EpochPhase) private _settlementPhase; // Closed..Claimable; None/Active are derived
    mapping(uint256 => uint256) public epochClosedAt;        // timestamp the epoch was closed
    mapping(uint256 => uint256) public settlementWindowStart; // timestamp the settlement window opened
    uint256 public settlementWindowDuration;                 // seconds the window must stay open before finalize
    uint256 public constant DEFAULT_SETTLEMENT_WINDOW = 1 hours; // VULN-073: non-zero default barrier
    uint256 public constant MIN_SETTLEMENT_WINDOW = 1 hours;     // VULN-073 floor: the barrier cannot collapse to zero
    uint256 public lastFinalizedEpoch;                       // VULN-069: highest epoch whose accumulator prefix is frozen

    // ============ Phase 4a (absorbs deferred 2c): global activated-stake accumulator ============
    // Pull-based proportional rewards need the total activated stake at a closed epoch
    // (the denominator) resolvable in O(log) without the legacy O(V) distribution loop.
    //
    // Lazy/self-service settlement (Phase 3d) decouples a stake change's *effective epoch*
    // from *when* its delta is applied, so deltas for an already-closed epoch can arrive out
    // of order. A plain sorted array is therefore unsound. Instead we keep a Fenwick/BIT keyed
    // by epoch id: each activated-stake delta is added at its effective epoch, and
    // totalActivatedStakeAtEpochClose(E) is the prefix sum over epochs <= E. Both update and
    // query are O(log MAX_EPOCH) and order-independent. The settlement-window FSM gates when an
    // epoch's prefix is considered frozen for claims (Phase 4b).
    uint256 public globalActivatedStake;                     // current total over reporting vaults (== prefix at +inf)
    mapping(uint256 => int256) private _stakeBit;            // Fenwick tree nodes (1-indexed by epoch)
    uint256 private constant _STAKE_BIT_SIZE = 1 << 40;      // generous epoch-id bound for the BIT
    // VULN-080: last activated stake each vault reported, so deltas reconcile against the
    // controller's own book instead of blindly trusting the caller-supplied oldStake.
    mapping(address => uint256) public lastReportedStake;

    // ============ Phase 3e: pending queue activation index ============
    // Vaults with a non-empty queue register their pinned activation epoch here when the
    // queue window opens. Permissionless batch settlement drains the list; epoch start
    // inlines a bounded batch then gates on an empty cohort before base-yield distribute.
    mapping(uint256 => address[]) private _pendingActivationVaults;
    mapping(address => uint256) public pendingActivationPinOf;
    mapping(address => uint256) private _pendingActivationIndex; // 1-based index in cohort array
    uint256 public constant INLINE_SETTLE_BATCH = 25;

    event PendingActivationRegistered(address indexed vault, uint256 indexed activationEpoch);
    event PendingActivationCleared(address indexed vault, uint256 indexed activationEpoch);
    event PendingActivationEvicted(address indexed vault, uint256 indexed activationEpoch);

    event GlobalStakeDeltaRecorded(uint256 indexed effectiveEpoch, uint256 newGlobalActivatedStake);

    struct GlobalEpoch {
        uint256 epochId;
        uint256 startTime;
        uint256 endTime;
        bool isActive;
        bool isClosed;
    }
    
    // Pending epoch (for initialization/testing)
    struct PendingEpoch {
        uint256 startTime;
        uint256 endTime;
        bool exists;
    }
    
    PendingEpoch public pendingEpoch;
    
    event EpochStarted(uint256 indexed epochId, uint256 startTime, uint256 endTime);
    event EpochClosed(uint256 indexed epochId);
    event SettlementWindowDurationUpdated(uint256 duration);
    event SettlementWindowOpened(uint256 indexed epochId, uint256 windowStart, uint256 windowEnd);
    event EpochSettlementFinalized(uint256 indexed epochId);
    event EpochClaimsOpened(uint256 indexed epochId);
    event PendingEpochCreated(uint256 startTime, uint256 endTime);
    event PendingEpochActivated(uint256 indexed epochId);
    event VaultRegistered(address indexed vault);
    event VaultDeregistered(address indexed vault);
    event TransitionsPaused();
    event TransitionsResumed();
    event RankingSubmissionUpdated(address indexed newRankingSubmission);
    event AuthorizedFactoryUpdated(address indexed newFactory);
    event RewardsPoolUpdated(address indexed newRewardsPool);
    event EpochTransitionSignaled(uint256 indexed epochId, uint256 timestamp);
    event OracleMetricsSubmitted(uint256 indexed epochId, address indexed vaultAddress, uint256 newlyActiveVulnerabilitiesCount);
    event OracleMetricsSuperseded(
        uint256 indexed epochId,
        address indexed vaultAddress,
        uint256 indexed revision,
        uint256 previousNewlyActiveVulnerabilitiesCount,
        uint256 newNewlyActiveVulnerabilitiesCount
    );
    event OracleCheckpointSubmitted(
        uint256 indexed epochId,
        address indexed vaultAddress,
        bytes32 indexed projectKey,
        bytes32 inputsRoot,
        bytes32 transitionsRoot,
        bytes32 snapshotId,
        uint256 newlyActiveVulnerabilitiesCount
    );
    event OracleCheckpointSuperseded(
        uint256 indexed epochId,
        address indexed vaultAddress,
        uint256 indexed revision,
        bytes32 previousSnapshotId,
        bytes32 newSnapshotId,
        uint256 previousSubmittedAt
    );

    struct OracleMetric {
        address vaultAddress;
        uint256 newlyActiveVulnerabilitiesCount;
    }

    struct OracleCheckpointInput {
        address vaultAddress;
        bytes32 projectKey;
        bytes32 inputsRoot;
        bytes32 transitionsRoot;
        bytes32 snapshotId;
        uint256 newlyActiveVulnerabilitiesCount;
    }

    struct OracleCheckpoint {
        address vaultAddress;
        bytes32 projectKey;
        bytes32 inputsRoot;
        bytes32 transitionsRoot;
        bytes32 snapshotId;
        uint256 newlyActiveVulnerabilitiesCount;
        uint256 submittedAt;
    }
    
    mapping(uint256 => mapping(address => OracleMetric)) public epochVaultOracleMetrics;
    mapping(uint256 => mapping(address => OracleCheckpoint)) private oracleCheckpoints;
    mapping(uint256 => mapping(address => uint256)) public oracleMetricRevision;
    mapping(uint256 => mapping(address => uint256)) public checkpointRevision;

    constructor() Ownable() {
        currentEpochId = 0;
        // VULN-073: a non-zero default settlement window so Closed -> Claimable cannot
        // collapse into a single block. Owner may tune via setSettlementWindowDuration.
        settlementWindowDuration = DEFAULT_SETTLEMENT_WINDOW;
        pendingEpoch = PendingEpoch({
            startTime: 0,
            endTime: 0,
            exists: false
        });
    }
    
    // ============ Set authorized factory ============
    function setAuthorizedFactory(address factory) external onlyOwner {
        authorizedFactory = factory;
        emit AuthorizedFactoryUpdated(factory);
    }
    
    // ============ T2: Set RewardsPool reference ============
    function setRewardsPool(address _rewardsPool) external onlyOwner {
        // Allow setting to zero address to temporarily disable auto-distribution
        rewardsPool = _rewardsPool;
        emit RewardsPoolUpdated(_rewardsPool);
    }

    function setAuthorizedRelayer(address _relayer) external onlyOwner {
        require(_relayer != address(0), "EpochController: zero relayer");
        authorizedRelayer = _relayer;
    }

    function setRankingSubmission(address _rankingSubmission) external onlyOwner {
        rankingSubmission = _rankingSubmission;
        lastRankingSyncedEpoch = 0;
        emit RankingSubmissionUpdated(_rankingSubmission);
    }

    function syncRankingForEpoch(uint256 epochId) external onlyOwner {
        require(rankingSubmission != address(0), "EpochController: ranking submission not set");
        IRankingEpochHook(rankingSubmission).onEpochStart(epochId);
    }

    function syncRankingUpTo(uint256 targetEpoch) external onlyOwner {
        _syncRankingUpTo(targetEpoch);
    }

    function _syncRankingUpTo(uint256 targetEpoch) internal {
        require(rankingSubmission != address(0), "EpochController: ranking submission not set");
        if (targetEpoch <= lastRankingSyncedEpoch) {
            return;
        }
        for (uint256 i = lastRankingSyncedEpoch + 1; i <= targetEpoch; i++) {
            IRankingEpochHook(rankingSubmission).onEpochStart(i);
        }
        lastRankingSyncedEpoch = targetEpoch;
    }
    
    // ============ EC-01: Register vault (by owner or authorized factory) ============
    function registerVault(address vault) external {
        require(msg.sender == owner() || msg.sender == authorizedFactory, "EpochController: not authorized");
        require(vault != address(0), "EpochController: invalid vault");
        require(!isRegistered[vault], "EpochController: already registered");
        
        registeredVaults.push(vault);
        isRegistered[vault] = true;
        
        // T1: Track registration epoch to block mid-epoch registrations from rewards
        // Set to next epoch (currentEpochId + 1) to indicate vault was registered during current epoch
        // This ensures vaults registered mid-epoch don't get snapshots for the current epoch
        vaultRegistrationEpoch[vault] = currentEpochId + 1;

        // Phase 4a: pull the vault's existing activated stake into the global accumulator
        // and flip it into reporting mode so future mutations report deltas. Wrapped in
        // try/catch so legacy/non-conforming registered contracts (e.g. VaultStaking) that
        // do not implement pull accounting simply stay off the global accumulator.
        try IVault(vault).joinGlobalStakeAccounting() returns (uint256 joinStake, uint256 effEpoch) {
            // VULN-080/082: seed the reconciliation book so the first reported delta and any
            // re-registration round-trip nets out cleanly.
            lastReportedStake[vault] = joinStake;
            if (joinStake > 0) {
                _applyGlobalStakeDelta(effEpoch, 0, joinStake);
            }
        } catch {
            // Registered contract does not participate in pull accounting.
        }

        emit VaultRegistered(vault);
    }

    // ============ Phase 3e: pending queue activation registry ============

    function pendingActivationCount(uint256 activationEpoch) external view returns (uint256) {
        return _pendingActivationVaults[activationEpoch].length;
    }

    function registerPendingActivation(uint256 activationEpoch) external {
        require(isRegistered[msg.sender], "EpochController: caller not registered vault");
        require(activationEpoch > 0, "EpochController: bad activation epoch");
        require(pendingActivationPinOf[msg.sender] == 0, "EpochController: already pending");
        _pendingActivationVaults[activationEpoch].push(msg.sender);
        _pendingActivationIndex[msg.sender] = _pendingActivationVaults[activationEpoch].length;
        pendingActivationPinOf[msg.sender] = activationEpoch;
        emit PendingActivationRegistered(msg.sender, activationEpoch);
    }

    function clearPendingActivation() external {
        require(isRegistered[msg.sender], "EpochController: caller not registered vault");
        if (pendingActivationPinOf[msg.sender] == 0) {
            return;
        }
        _removePendingActivation(msg.sender);
    }

    function settlePendingActivations(uint256 activationEpoch, uint256 maxVaults) external returns (uint256 processed) {
        require(maxVaults > 0, "EpochController: maxVaults must be > 0");
        return _processPendingActivations(activationEpoch, maxVaults);
    }

    function _removePendingActivation(address vault) internal {
        uint256 pin = pendingActivationPinOf[vault];
        if (pin == 0) {
            return;
        }
        address[] storage list = _pendingActivationVaults[pin];
        uint256 idx = _pendingActivationIndex[vault];
        require(idx > 0 && idx <= list.length, "EpochController: bad pending index");
        uint256 lastIdx = list.length;
        if (idx != lastIdx) {
            address lastVault = list[lastIdx - 1];
            list[idx - 1] = lastVault;
            _pendingActivationIndex[lastVault] = idx;
        }
        list.pop();
        delete _pendingActivationIndex[vault];
        pendingActivationPinOf[vault] = 0;
        emit PendingActivationCleared(vault, pin);
    }

    function _evictPendingActivation(address vault) internal {
        uint256 pin = pendingActivationPinOf[vault];
        if (pin == 0) {
            return;
        }
        _removePendingActivation(vault);
        emit PendingActivationEvicted(vault, pin);
    }

    function _vaultSleeveWiringId(address vaultAddr) internal view returns (bytes32 wiringId) {
        (bool ok, bytes memory data) = vaultAddr.staticcall(
            abi.encodeWithSignature("controllerToSleeve(address)", address(this))
        );
        if (ok && data.length == 32) {
            wiringId = abi.decode(data, (bytes32));
        }
        if (wiringId == bytes32(0)) {
            (bool okDefault, bytes memory defaultData) = vaultAddr.staticcall(
                abi.encodeWithSignature("defaultWiringId()")
            );
            if (okDefault && defaultData.length == 32) {
                wiringId = abi.decode(defaultData, (bytes32));
            }
        }
    }

    function _vaultQueuedForSleeve(address vaultAddr, bytes32 wiringId) internal view returns (uint256 queued) {
        bytes32 defaultId;
        (bool okDefault, bytes memory defaultData) = vaultAddr.staticcall(
            abi.encodeWithSignature("defaultWiringId()")
        );
        if (okDefault && defaultData.length == 32) {
            defaultId = abi.decode(defaultData, (bytes32));
        }
        if (wiringId == defaultId) {
            (bool okPrimary, bytes memory primaryData) = vaultAddr.staticcall(
                abi.encodeWithSignature("totalQueuedAssets()")
            );
            if (okPrimary && primaryData.length == 32) {
                return abi.decode(primaryData, (uint256));
            }
            return 0;
        }
        (bool okSleeve, bytes memory sleeveData) = vaultAddr.staticcall(
            abi.encodeWithSignature("sleeveTotalQueued(bytes32)", wiringId)
        );
        if (okSleeve && sleeveData.length == 32) {
            return abi.decode(sleeveData, (uint256));
        }
        return 0;
    }

    function _processPendingActivations(uint256 activationEpoch, uint256 maxVaults) internal returns (uint256 processed) {
        address[] storage pending = _pendingActivationVaults[activationEpoch];
        while (processed < maxVaults && pending.length > 0) {
            address vaultAddr = pending[pending.length - 1];
            processed++;

            if (pendingActivationPinOf[vaultAddr] == 0) {
                pending.pop();
                continue;
            }

            bytes32 wiringId = _vaultSleeveWiringId(vaultAddr);
            if (wiringId == bytes32(0)) {
                _evictPendingActivation(vaultAddr);
                continue;
            }

            uint256 queuedBefore = _vaultQueuedForSleeve(vaultAddr, wiringId);
            if (queuedBefore == 0) {
                _removePendingActivation(vaultAddr);
                continue;
            }

            (bool ok,) = vaultAddr.call(abi.encodeWithSignature("settleSleeveQueuedActivation(bytes32)", wiringId));
            if (!ok) {
                _evictPendingActivation(vaultAddr);
                continue;
            }

            if (_vaultQueuedForSleeve(vaultAddr, wiringId) == 0) {
                _removePendingActivation(vaultAddr);
            }
        }
    }

    function _settlePendingActivationsAtEpochStart(uint256 activationEpoch) internal {
        _processPendingActivations(activationEpoch, INLINE_SETTLE_BATCH);
        require(_pendingActivationVaults[activationEpoch].length == 0, "EpochController: unsettled matured queues");
    }
    
    // ============ EC-02: Deregister vault ============
    function deregisterVault(address vault) external {
        require(msg.sender == owner() || msg.sender == authorizedFactory, "EpochController: not authorized");
        
        require(isRegistered[vault], "EpochController: not registered");
        isRegistered[vault] = false;

        if (pendingActivationPinOf[vault] != 0) {
            _removePendingActivation(vault);
        }

        // Phase 4a: remove the vault's reported stake from the global accumulator and stop
        // its reporting so later mutations don't touch the global total. try/catch mirrors
        // registerVault so legacy/non-conforming registered contracts deregister cleanly.
        try IVault(vault).leaveGlobalStakeAccounting() returns (uint256 leaveStake, uint256 effEpoch) {
            // VULN-080/082: clear the reconciliation book so a later re-registration starts
            // from a clean slate and the leave/join round-trip nets out at frozen prefixes.
            lastReportedStake[vault] = 0;
            if (leaveStake > 0) {
                _applyGlobalStakeDelta(effEpoch, leaveStake, 0);
            }
        } catch {
            // Registered contract does not participate in pull accounting.
        }

        // Remove vault from array to prevent gas inefficiency and unbounded loop issues
        uint256 length = registeredVaults.length;
        for (uint256 i = 0; i < length; i++) {
            if (registeredVaults[i] == vault) {
                // Move last element to this position
                registeredVaults[i] = registeredVaults[length - 1];
                // Remove last element
                registeredVaults.pop();
                break;
            }
        }
        
        emit VaultDeregistered(vault);
    }

    // ============ Phase 4a: global activated-stake accumulator (Fenwick/BIT) ============

    function _stakeBitUpdate(uint256 epoch, int256 delta) internal {
        // 1-indexed Fenwick update; epoch ids start at 1.
        for (uint256 i = epoch; i != 0 && i <= _STAKE_BIT_SIZE; i += (i & (~i + 1))) {
            _stakeBit[i] += delta;
        }
    }

    function _stakeBitPrefix(uint256 epoch) internal view returns (int256 sum) {
        for (uint256 i = epoch; i != 0; i -= (i & (~i + 1))) {
            sum += _stakeBit[i];
        }
    }

    function _applyGlobalStakeDelta(uint256 effectiveEpoch, uint256 oldStake, uint256 newStake) internal {
        if (newStake == oldStake) {
            return;
        }
        // VULN-069: a stake delta reported for an already-finalized epoch must not mutate
        // that epoch's frozen prefix. Land late deltas at the first still-open epoch so
        // settle-before-finalize is enforced without bricking late self-service settlement.
        if (effectiveEpoch <= lastFinalizedEpoch) {
            effectiveEpoch = lastFinalizedEpoch + 1;
        }
        // VULN-083: never silently no-op a delta because the Fenwick index is out of range
        // while globalActivatedStake still moves; the two books would diverge.
        require(effectiveEpoch <= _STAKE_BIT_SIZE, "EpochController: epoch exceeds accumulator bound");
        if (newStake > oldStake) {
            uint256 inc = newStake - oldStake;
            globalActivatedStake += inc;
            _stakeBitUpdate(effectiveEpoch, int256(inc));
        } else {
            uint256 dec = oldStake - newStake;
            // VULN-079: keep globalActivatedStake and the Fenwick prefix consistent. Both
            // books move by exactly `dec`; a saturating floor here would desync them.
            globalActivatedStake -= dec;
            _stakeBitUpdate(effectiveEpoch, -int256(dec));
        }
        emit GlobalStakeDeltaRecorded(effectiveEpoch, globalActivatedStake);
    }

    /**
     * @notice Registered vaults report each activated-stake mutation so the global
     *         accumulator can resolve the per-epoch reward denominator without an O(V) loop.
     * @param effectiveEpoch The epoch from which `newStake` is in force (vault's checkpoint epoch).
     * @param oldStake The vault's previously reported activated stake.
     * @param newStake The vault's new activated stake.
     */
    function recordVaultActivatedStakeDelta(uint256 effectiveEpoch, uint256 oldStake, uint256 newStake) external {
        require(isRegistered[msg.sender], "EpochController: caller not registered vault");
        require(effectiveEpoch > 0, "EpochController: bad effective epoch");
        // VULN-080: reconcile against the controller's own record of the vault's last
        // reported stake instead of trusting the caller-supplied oldStake. This prevents a
        // registered vault from injecting an arbitrary delta into the global denominator.
        require(oldStake == lastReportedStake[msg.sender], "EpochController: stale stake reconciliation");
        lastReportedStake[msg.sender] = newStake;
        _applyGlobalStakeDelta(effectiveEpoch, oldStake, newStake);
    }

    /**
     * @notice Total activated stake across reporting vaults as of the close of `epochId`.
     * @dev Prefix sum of all effective-epoch deltas with epoch <= epochId (O(log)).
     */
    function totalActivatedStakeAtEpochClose(uint256 epochId) external view returns (uint256) {
        if (epochId == 0) {
            return 0;
        }
        int256 s = _stakeBitPrefix(epochId);
        return s > 0 ? uint256(s) : 0;
    }
    
    // ============ Initialize with pending epoch (testing only) ============
    function initializeWithPendingEpoch(uint256 startTime, uint256 endTime) external onlyOwner {
        require(currentEpochId == 0, "EpochController: already initialized");
        require(!pendingEpoch.exists, "EpochController: pending epoch already exists");
        require(endTime > startTime, "EpochController: endTime must be > startTime");
        
        pendingEpoch = PendingEpoch({
            startTime: startTime,
            endTime: endTime,
            exists: true
        });
        
        emit PendingEpochCreated(startTime, endTime);
    }
    
    function submitOracleMetrics(uint256 _epochId, OracleMetric[] memory _metrics) external onlyAuthorizedRelayer {
        require(_epochId <= currentEpochId, "EpochController: metrics for future epoch");
        for (uint256 i = 0; i < _metrics.length; i++) {
            OracleMetric memory metric = _metrics[i];
            require(isRegistered[metric.vaultAddress], "EpochController: vault not registered");
            OracleMetric memory previousMetric = epochVaultOracleMetrics[_epochId][metric.vaultAddress];
            uint256 nextRevision = oracleMetricRevision[_epochId][metric.vaultAddress] + 1;
            if (oracleMetricRevision[_epochId][metric.vaultAddress] != 0) {
                emit OracleMetricsSuperseded(
                    _epochId,
                    metric.vaultAddress,
                    nextRevision,
                    previousMetric.newlyActiveVulnerabilitiesCount,
                    metric.newlyActiveVulnerabilitiesCount
                );
            }
            epochVaultOracleMetrics[_epochId][metric.vaultAddress] = metric;
            oracleMetricRevision[_epochId][metric.vaultAddress] = nextRevision;
            emit OracleMetricsSubmitted(_epochId, metric.vaultAddress, metric.newlyActiveVulnerabilitiesCount);
        }
    }

    function submitOracleCheckpoints(uint256 _epochId, OracleCheckpointInput[] memory _checkpoints) external onlyAuthorizedRelayer {
        require(_epochId <= currentEpochId, "EpochController: checkpoints for future epoch");
        for (uint256 i = 0; i < _checkpoints.length; i++) {
            OracleCheckpointInput memory checkpoint = _checkpoints[i];
            require(isRegistered[checkpoint.vaultAddress], "EpochController: vault not registered");
            OracleCheckpoint memory previousCheckpoint = oracleCheckpoints[_epochId][checkpoint.vaultAddress];
            OracleMetric memory previousMetric = epochVaultOracleMetrics[_epochId][checkpoint.vaultAddress];
            uint256 nextCheckpointRevision = checkpointRevision[_epochId][checkpoint.vaultAddress] + 1;
            uint256 nextMetricRevision = oracleMetricRevision[_epochId][checkpoint.vaultAddress] + 1;

            if (previousCheckpoint.submittedAt != 0) {
                emit OracleCheckpointSuperseded(
                    _epochId,
                    checkpoint.vaultAddress,
                    nextCheckpointRevision,
                    previousCheckpoint.snapshotId,
                    checkpoint.snapshotId,
                    previousCheckpoint.submittedAt
                );
            }
            if (oracleMetricRevision[_epochId][checkpoint.vaultAddress] != 0) {
                emit OracleMetricsSuperseded(
                    _epochId,
                    checkpoint.vaultAddress,
                    nextMetricRevision,
                    previousMetric.newlyActiveVulnerabilitiesCount,
                    checkpoint.newlyActiveVulnerabilitiesCount
                );
            }

            oracleCheckpoints[_epochId][checkpoint.vaultAddress] = OracleCheckpoint({
                vaultAddress: checkpoint.vaultAddress,
                projectKey: checkpoint.projectKey,
                inputsRoot: checkpoint.inputsRoot,
                transitionsRoot: checkpoint.transitionsRoot,
                snapshotId: checkpoint.snapshotId,
                newlyActiveVulnerabilitiesCount: checkpoint.newlyActiveVulnerabilitiesCount,
                submittedAt: block.timestamp
            });
            checkpointRevision[_epochId][checkpoint.vaultAddress] = nextCheckpointRevision;

            epochVaultOracleMetrics[_epochId][checkpoint.vaultAddress] = OracleMetric({
                vaultAddress: checkpoint.vaultAddress,
                newlyActiveVulnerabilitiesCount: checkpoint.newlyActiveVulnerabilitiesCount
            });
            oracleMetricRevision[_epochId][checkpoint.vaultAddress] = nextMetricRevision;

            emit OracleMetricsSubmitted(
                _epochId,
                checkpoint.vaultAddress,
                checkpoint.newlyActiveVulnerabilitiesCount
            );
            emit OracleCheckpointSubmitted(
                _epochId,
                checkpoint.vaultAddress,
                checkpoint.projectKey,
                checkpoint.inputsRoot,
                checkpoint.transitionsRoot,
                checkpoint.snapshotId,
                checkpoint.newlyActiveVulnerabilitiesCount
            );
        }
    }

    function hasOracleCheckpoint(uint256 epochId, address vaultAddress) external view returns (bool) {
        return oracleCheckpoints[epochId][vaultAddress].submittedAt != 0;
    }

    function getOracleCheckpoint(uint256 epochId, address vaultAddress) external view returns (OracleCheckpoint memory) {
        return oracleCheckpoints[epochId][vaultAddress];
    }

    function getOracleCoverage(uint256 epochId) external view returns (uint256 totalVaults, uint256 submittedVaults, uint256 newlyImpactedVaults) {
        totalVaults = registeredVaults.length;
        for (uint256 i = 0; i < registeredVaults.length; i++) {
            address vaultAddress = registeredVaults[i];
            OracleCheckpoint storage checkpoint = oracleCheckpoints[epochId][vaultAddress];
            if (checkpoint.submittedAt == 0) {
                continue;
            }
            submittedVaults++;
            if (checkpoint.newlyActiveVulnerabilitiesCount > 0) {
                newlyImpactedVaults++;
            }
        }
    }

    modifier onlyAuthorizedRelayer() {
        require(msg.sender == authorizedRelayer, "EpochController: Only authorized relayer can call");
        _;
    }
    
    // ============ Activate pending epoch ============
    function activatePendingEpoch() external {
        require(msg.sender == owner() || msg.sender == authorizedRelayer, "EpochController: not authorized");
        require(!transitionsPaused, "EpochController: transitions paused");
        require(pendingEpoch.exists, "EpochController: no pending epoch");
        require(currentEpochId == 0, "EpochController: epochs already started");
        
        // FR-05: Allow delayed start (but don't require it for pending activation)
        // If startTime is in the future, we still activate but use current time as activation cutoff
        uint256 activationCutoff = useCallTimeForSnapshot ? block.timestamp : 
            (block.timestamp >= pendingEpoch.startTime ? block.timestamp : pendingEpoch.startTime);
        
        // Increment global epoch ID
        currentEpochId++;
        
        // Create new global epoch from pending
        epochs[currentEpochId] = GlobalEpoch({
            epochId: currentEpochId,
            startTime: activationCutoff,
            endTime: pendingEpoch.endTime,
            isActive: true,
            isClosed: false
        });
        
        // Clear pending epoch
        pendingEpoch.exists = false;

        // 3e: inline-settle matured queues for this activation epoch before distribute.
        if (currentEpochId > 0) {
            _settlePendingActivationsAtEpochStart(currentEpochId);
        }
        
        // T2: Check and auto-distribute pending distributions before starting new epoch
        if (rewardsPool != address(0) && currentEpochId > 0) {
            uint256 previousEpochId = currentEpochId - 1;
            try RewardsPool(rewardsPool).checkAndAutoDistribute(previousEpochId) {
                // Auto-distribution succeeded or was skipped
            } catch {
                // Don't revert - auto-distribution failure shouldn't block epoch start
            }
            try RewardsPool(rewardsPool).tryAutoFundRiskPayoutForEpochStart(currentEpochId) {
                // Automatic risk funding succeeded or was skipped
            } catch {
                // Don't revert - failure shouldn't block epoch start
            }
            try RewardsPool(rewardsPool).tryAutoSeedBaseYieldPotForEpochStart(currentEpochId) {
                // Auto-seed base-yield pot succeeded or was skipped
            } catch {
                // Don't revert - failure shouldn't block epoch start
            }
        }
        
        // 3a: per-vault onEpochStart push removed (O(1) epoch start). The vault
        // hook was a no-op emitter; the canonical signal is the epoch-level
        // EpochStarted event below.

        if (rankingSubmission != address(0)) {
            _syncRankingUpTo(currentEpochId);
        }
        
        emit PendingEpochActivated(currentEpochId);
        emit EpochStarted(currentEpochId, activationCutoff, pendingEpoch.endTime);
    }
    
    // ============ UC-03: Start global epoch ============
    function startEpoch(uint256 startTime, uint256 endTime) external {
        require(msg.sender == owner() || msg.sender == authorizedRelayer, "EpochController: not authorized");
        require(!transitionsPaused, "EpochController: transitions paused");
        
        // FR-04: Prevent overlapping epochs
        GlobalEpoch storage currentEpoch = epochs[currentEpochId];
        
        // Debug logging for epoch overlap check
        
        require(!currentEpoch.isActive || currentEpoch.isClosed, "EpochController: epoch overlap");
        
        // FR-05: Allow delayed start
        require(block.timestamp >= startTime, "EpochController: start time not reached");
        require(endTime > startTime, "EpochController: endTime must be > startTime");
        
        // Increment global epoch ID
        currentEpochId++;
        
        // Determine activation cutoff time (FR-06)
        uint256 activationCutoff = useCallTimeForSnapshot ? block.timestamp : startTime;
        
        // Create new global epoch
        epochs[currentEpochId] = GlobalEpoch({
            epochId: currentEpochId,
            startTime: activationCutoff,
            endTime: endTime,
            isActive: true,
            isClosed: false
        });

        // 3e: inline-settle matured queues for this activation epoch before distribute.
        _settlePendingActivationsAtEpochStart(currentEpochId);
        
        // T2: Check and auto-distribute pending distributions before starting new epoch
        if (rewardsPool != address(0) && currentEpochId > 0) {
            uint256 previousEpochId = currentEpochId - 1;
            try RewardsPool(rewardsPool).checkAndAutoDistribute(previousEpochId) {
                // Auto-distribution succeeded or was skipped
            } catch {
                // Don't revert - auto-distribution failure shouldn't block epoch start
            }
            try RewardsPool(rewardsPool).tryAutoFundRiskPayoutForEpochStart(currentEpochId) {
                // Automatic risk funding succeeded or was skipped
            } catch {
                // Don't revert - failure shouldn't block epoch start
            }
            try RewardsPool(rewardsPool).tryAutoSeedBaseYieldPotForEpochStart(currentEpochId) {
                // Auto-seed base-yield pot succeeded or was skipped
            } catch {
                // Don't revert - failure shouldn't block epoch start
            }
        }
        
        // 3a: per-vault onEpochStart push removed (O(1) epoch start). The vault
        // hook was a no-op emitter; the canonical signal is the epoch-level
        // EpochStarted event below.

        if (rankingSubmission != address(0)) {
            _syncRankingUpTo(currentEpochId);
        }
        
        emit EpochStarted(currentEpochId, activationCutoff, endTime);
    }
    
    // ============ UC-05: Close global epoch ============
    function closeEpoch() external {
        // FR-01: Permissionless close if enabled, otherwise owner only
        bool canClose = permissionlessClose || msg.sender == owner() || msg.sender == authorizedRelayer;
        require(canClose, "EpochController: not authorized");
        require(!transitionsPaused, "EpochController: transitions paused");
        
        GlobalEpoch storage epoch = epochs[currentEpochId];
        
        // Debug logging for closeEpoch
        
        require(epoch.isActive && !epoch.isClosed, "EpochController: epoch not active");
        require(block.timestamp >= epoch.endTime, "EpochController: epoch not ended");
        
        // Mark epoch as closed
        epoch.isClosed = true;
        epoch.isActive = false;

        // 3c: enter the additive settlement FSM at Closed.
        _settlementPhase[currentEpochId] = EpochPhase.Closed;
        epochClosedAt[currentEpochId] = block.timestamp;
        
        
        // 3d (=2d-c): the O(V) per-vault onEpochClose push loop has been removed.
        // Stake-at-close is resolved lazily from each vault's checkpoint history
        // (stakeAtEpochClose / getEpochEndStake). Matured queues are activated at the
        // next epoch start via the Phase 3e pending index (inline batch + gate) and the
        // permissionless settlePendingActivations batcher; settleQueuedActivation() remains
        // the single activation implementation.
        emit EpochTransitionSignaled(currentEpochId, block.timestamp);
        emit EpochClosed(currentEpochId);
    }
    
    // ============ Phase 3 (3c): settlement-phase transitions ============
    function setSettlementWindowDuration(uint256 duration) external onlyOwner {
        // VULN-073 floor: the settlement window is the freeze barrier for pull enable/claim;
        // it must never collapse to zero (or near-zero) and let a denominator freeze before
        // late settlements mature.
        require(duration >= MIN_SETTLEMENT_WINDOW, "EpochController: window below minimum");
        settlementWindowDuration = duration;
        emit SettlementWindowDurationUpdated(duration);
    }

    /**
     * @notice Open the settlement window for a closed epoch (permissionless).
     * @dev Closed -> SettlementWindow. The window is the period during which late
     *      stake settlements / queued activations mature before accumulators freeze.
     */
    function openSettlementWindow(uint256 epochId) external {
        require(_settlementPhase[epochId] == EpochPhase.Closed, "EpochController: not closed");
        _settlementPhase[epochId] = EpochPhase.SettlementWindow;
        settlementWindowStart[epochId] = block.timestamp;
        emit SettlementWindowOpened(epochId, block.timestamp, block.timestamp + settlementWindowDuration);
    }

    /**
     * @notice Finalize an epoch's settlement once its window has elapsed (permissionless).
     * @dev SettlementWindow -> Finalized. From here the epoch's effective-stake
     *      accumulator is frozen (Phase 4).
     */
    function finalizeEpochSettlement(uint256 epochId) external {
        require(_settlementPhase[epochId] == EpochPhase.SettlementWindow, "EpochController: not in settlement window");
        require(
            block.timestamp >= settlementWindowStart[epochId] + settlementWindowDuration,
            "EpochController: settlement window open"
        );
        _settlementPhase[epochId] = EpochPhase.Finalized;
        // VULN-069: freeze this epoch's accumulator prefix; later deltas land beyond it.
        if (epochId > lastFinalizedEpoch) {
            lastFinalizedEpoch = epochId;
        }
        emit EpochSettlementFinalized(epochId);
    }

    /**
     * @notice Open pull-based claims for a finalized epoch (permissionless).
     * @dev Finalized -> Claimable.
     */
    function openEpochClaims(uint256 epochId) external {
        require(_settlementPhase[epochId] == EpochPhase.Finalized, "EpochController: not finalized");
        _settlementPhase[epochId] = EpochPhase.Claimable;
        emit EpochClaimsOpened(epochId);
    }

    /**
     * @notice Derived lifecycle phase for an epoch.
     */
    function epochPhase(uint256 epochId) external view returns (EpochPhase) {
        if (epochId == 0 || epochId > currentEpochId) {
            return EpochPhase.None;
        }
        GlobalEpoch storage epoch = epochs[epochId];
        if (epoch.startTime == 0 && epoch.endTime == 0) {
            return EpochPhase.None;
        }
        if (epoch.isActive && !epoch.isClosed) {
            return EpochPhase.Active;
        }
        EpochPhase phase = _settlementPhase[epochId];
        if (phase == EpochPhase.None) {
            // Closed via a path that predates the FSM marker: treat as Closed.
            return epoch.isClosed ? EpochPhase.Closed : EpochPhase.None;
        }
        return phase;
    }

    // ============ FR-10: Pause epoch transitions ============
    function pauseTransitions() external onlyOwner {
        transitionsPaused = true;
        emit TransitionsPaused();
    }
    
    function resumeTransitions() external onlyOwner {
        transitionsPaused = false;
        emit TransitionsResumed();
    }
    
    // ============ Configuration ============
    function setPermissionlessClose(bool _enabled) external onlyOwner {
        permissionlessClose = _enabled;
    }
    
    function setUseCallTimeForSnapshot(bool _enabled) external onlyOwner {
        useCallTimeForSnapshot = _enabled;
    }
    
    // ============ View functions ============
    function getCurrentEpoch() external view returns (GlobalEpoch memory) {
        return epochs[currentEpochId];
    }
    
    function isEpochActive(uint256 epochId) external view returns (bool) {
        return epochs[epochId].isActive;
    }
    
    function isEpochClosed(uint256 epochId) external view returns (bool) {
        return epochs[epochId].isClosed;
    }
    
    function epochStartTime(uint256 epochId) external view returns (uint256) {
        return epochs[epochId].startTime;
    }
    
    function epochEndTime(uint256 epochId) external view returns (uint256) {
        return epochs[epochId].endTime;
    }

    function getEpochIdAtTimestamp(uint256 timestamp) external view returns (uint256) {
        for (uint256 epochId = currentEpochId; epochId > 0; epochId--) {
            GlobalEpoch storage epoch = epochs[epochId];
            if (epoch.startTime == 0 && epoch.endTime == 0) {
                continue;
            }

            if (timestamp >= epoch.startTime && timestamp <= epoch.endTime) {
                return epochId;
            }
        }

        return 0;
    }
    
    function getRegisteredVaults() external view returns (address[] memory) {
        return registeredVaults;
    }
    
    function getRegisteredVaultCount() external view returns (uint256) {
        return registeredVaults.length;
    }
    
    function hasPendingEpoch() external view returns (bool) {
        return pendingEpoch.exists;
    }
    
    function getPendingEpoch() external view returns (PendingEpoch memory) {
        return pendingEpoch;
    }
}

