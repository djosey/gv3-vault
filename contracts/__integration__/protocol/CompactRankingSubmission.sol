// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/IRankingModuleNoStars.sol";
import "./interfaces/IRankingEpochHook.sol";
import "./interfaces/IEpochController.sol";

interface IVault {
    function queuedAssets(address user) external view returns (uint256);
    function activatedStakePool() external view returns (uint256);
    function getUserDepositsPool() external view returns (uint256);
    function queueExistingDeposit(uint256 assets) external;
    function queueExistingDepositFor(address user, uint256 assets) external;
    function queueToSleeveFor(address user, bytes32 wiringId, uint256 assets) external;
    function controllerToSleeve(address controller) external view returns (bytes32);
    function defaultWiringId() external view returns (bytes32);
    function sleeveQueuedAssets(bytes32 wiringId, address user) external view returns (uint256);
    function wiringActivatedStake(bytes32 wiringId) external view returns (uint256);
    function balanceOf(address user) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function owner() external view returns (address);
    function vaultParams()
        external
        view
        returns (
            uint256 minDeposit,
            uint16 entryManagerBps,
            uint16 exitVaultBps,
            uint16 injectionManagerBps,
            uint16 managementManagerBps
        );
}

/**
 * @title CompactRankingSubmission
 * @notice Epoch-based project rankings: risk percentage per project only (10 bits per project, no score/stars).
 * @dev Same lifecycle as RankingSubmission; incompatible packed encoding (CODEC_VERSION 2).
 */
contract CompactRankingSubmission is Ownable, IRankingModuleNoStars, IRankingEpochHook {
    // Reference to EpochController for epoch management
    IEpochController public epochController;
    
    // Reference to Vault for stake management
    IVault public vault;
    
    // Project registry per epoch (append-only)
    mapping(uint256 => bytes32[]) public epochProjectIds;
    mapping(uint256 => mapping(bytes32 => string)) public projectNames; // epoch => projectId => name
    mapping(uint256 => mapping(bytes32 => string)) public projectRoots; // epoch => projectId => oracle project root
    mapping(uint256 => mapping(bytes32 => uint256)) private epochProjectIndexPlusOne;
    // Raw per-epoch count: nonzero only for "origin" epochs that physically store a registry.
    // External reads go through the resolved epochProjectCount(uint256) getter below.
    mapping(uint256 => uint256) private _epochProjectCount;
    mapping(uint256 => bool) public epochProjectsInitialized;

    // Registry versioning: epochs sharing an unchanged project set share a version,
    // so carry-forward is by reference rather than a per-epoch recopy.
    uint256 public currentRegistryVersion;
    mapping(uint256 => uint256) public epochRegistryVersion;
    // Redirect map: epoch => origin epoch that physically stores its registry (0 = self/origin).
    mapping(uint256 => uint256) public epochRegistrySource;

    // Pending project registries (staged for future epochs)
    mapping(uint256 => bytes32[]) public pendingProjectIds;
    mapping(uint256 => mapping(bytes32 => string)) public pendingProjectNames;
    mapping(uint256 => mapping(bytes32 => string)) public pendingProjectRoots;
    mapping(uint256 => mapping(bytes32 => uint256)) private pendingProjectIndexPlusOne;
    mapping(uint256 => mapping(bytes32 => bool)) public pendingProjectExists;
    /// @dev 0 = no pending registry for this target epoch. Non-zero encodes the active epoch when
    ///      the registry was created as (activeEpoch + 1), so epoch 0 does not collide with “unset”.
    mapping(uint256 => uint256) public pendingRegistryCreatedEpoch;
    
    // Vault submissions per epoch: epoch => vault => packed uint256[]
    mapping(uint256 => mapping(address => uint256[])) public vaultSubmissions;

    // Staged submissions for the next epoch (vault => packed uint256[])
    mapping(address => uint256[]) public stagedSubmissions;
    mapping(address => bool) public hasStagedSubmission;
    address[] public stagedVaults;
    mapping(address => bool) public stagedVaultExists;
    mapping(address => uint256) public stagedEpoch;
    
    // Track which vault each user is staking in (for multi-vault support)
    mapping(address => address) public userVault;
    
    // Track if vault has submitted ranking for an epoch (to enable continuation)
    mapping(uint256 => mapping(address => bool)) public hasSubmitted;

    /// @dev Epoch of the vault's most recently persisted ranking (sticky carry-forward pointer).
    mapping(address => uint256) public lastSubmissionEpoch;
    
    // Finalization status per epoch
    mapping(uint256 => bool) public epochFinalized;
    mapping(uint256 => uint256) public epochFinalizedAt; // timestamp
    
    // Packing format: 10 bits per project — risk percentage only (0-999 representing 0-100%, scaled ×10)
    uint256 public constant CODEC_VERSION = 2;
    uint256 public constant BITS_PER_PROJECT = 10;
    uint256 public constant PERCENTAGE_BITS = 10;
    uint256 public constant MAX_PERCENTAGE = 999;
    
    event ProjectAdded(uint256 indexed epoch, uint256 indexed index, bytes32 indexed projectId, string name);
    event ProjectRemoved(uint256 indexed epoch, uint256 indexed index, bytes32 indexed projectId);
    event OracleProjectAdded(uint256 indexed epoch, uint256 indexed index, bytes32 indexed projectId, string projectRoot, string name);
    /// @notice Dev/bootstrap: projects seeded into pending bucket 1 before the first epoch activates.
    event FirstEpochOracleProjectsBootstrapped(uint256 indexed count);
    event EpochProjectsInitialized(uint256 indexed epoch, uint256 projectCount);
    event SubmissionUpdated(uint256 indexed epoch, address indexed user, address indexed vault, uint256 stakeQueued);
    event EpochFinalized(uint256 indexed epoch, uint256 projectCount, uint256 timestamp);
    event VaultSet(address indexed vault);
    event RankingContinued(uint256 indexed fromEpoch, uint256 indexed toEpoch, address indexed user);
    event EpochSynced(uint256 indexed epoch, uint256 projectCount, uint256 stagedVaults);
    event EpochSyncDelegateUpdated(address indexed delegate);

    /// @notice Optional IRankingModuleNoStars adapter allowed to call onEpochStart (forwarding from EpochController wiring).
    address public epochSyncDelegate;
    
    constructor(address _epochController) Ownable() {
        require(_epochController != address(0), "CompactCompactRankingSubmission: invalid EpochController");
        epochController = IEpochController(_epochController);
    }

    function setEpochSyncDelegate(address delegate) external onlyOwner {
        epochSyncDelegate = delegate;
        emit EpochSyncDelegateUpdated(delegate);
    }
    
    /**
     * @notice Set the vault contract for stake management (owner only)
     * @param _vault Address of the Vault contract
     */
    function setVault(address _vault) external onlyOwner {
        require(_vault != address(0), "CompactRankingSubmission: invalid vault");
        vault = IVault(_vault);
        emit VaultSet(_vault);
    }
    
    /**
     * @notice Get the active epoch ID from EpochController
     */
    function getActiveEpoch() public view returns (uint256) {
        return epochController.currentEpochId();
    }
    
    /**
     * @notice Check if an epoch is finalized
     */
    function isEpochFinalized(uint256 epochId) public view returns (bool) {
        return epochFinalized[epochId];
    }
    
    /**
     * @notice Resolve an epoch to the epoch that physically stores its registry.
     * @dev Carried epochs redirect to their origin; origins (or legacy epochs) resolve to themselves.
     */
    function _registryEpoch(uint256 epochId) internal view returns (uint256) {
        uint256 src = epochRegistrySource[epochId];
        return src == 0 ? epochId : src;
    }

    /**
     * @notice Number of projects in an epoch's registry (resolved through carry-forward references).
     */
    function epochProjectCount(uint256 epochId) public view returns (uint256) {
        return _epochProjectCount[_registryEpoch(epochId)];
    }

    /**
     * @notice Get project registry for an epoch (resolved through carry-forward references)
     */
    function getEpochProjectIds(uint256 epochId) public view returns (bytes32[] memory) {
        return epochProjectIds[_registryEpoch(epochId)];
    }

    /**
     * @notice Get pending project registry (for next-epoch submissions)
     */
    function getPendingProjectIds() public view returns (bytes32[] memory) {
        uint256 viewEpoch = _getPendingEpochView();
        return pendingProjectIds[viewEpoch];
    }

    /**
     * @notice Get pending project name for a project ID
     */
    function getPendingProjectName(bytes32 projectId) public view returns (string memory) {
        uint256 viewEpoch = _getPendingEpochView();
        return pendingProjectNames[viewEpoch][projectId];
    }
    
    /**
     * @notice Get project name for a specific epoch and project ID
     */
    function getProjectName(uint256 epochId, bytes32 projectId) public view returns (string memory) {
        return projectNames[_registryEpoch(epochId)][projectId];
    }

    /**
     * @notice Get oracle project root metadata for a specific epoch and project ID
     */
    function getProjectRoot(uint256 epochId, bytes32 projectId) public view returns (string memory) {
        return projectRoots[_registryEpoch(epochId)][projectId];
    }

    /**
     * @notice Deterministically derive the project key used by oracle-linked flows
     */
    function computeOracleProjectId(string memory projectRoot) public pure returns (bytes32) {
        require(bytes(projectRoot).length > 0, "CompactRankingSubmission: empty project root");
        return keccak256(bytes(projectRoot));
    }

    /**
     * @notice Resolve a project ID to the current index used in packed submissions
     */
    function getProjectIndex(uint256 epochId, bytes32 projectId) public view returns (uint256) {
        uint256 indexPlusOne = epochProjectIndexPlusOne[_registryEpoch(epochId)][projectId];
        require(indexPlusOne > 0, "CompactRankingSubmission: project not found");
        return indexPlusOne - 1;
    }

    /**
     * @notice Initialize project registry for an epoch by copying from previous epoch
     * @dev Idempotent; safe to call multiple times
     */
    function onEpochStart(uint256 epochId) external override(IRankingEpochHook, IRankingModuleNoStars) {
        require(
            msg.sender == address(epochController) || (epochSyncDelegate != address(0) && msg.sender == epochSyncDelegate),
            "CompactRankingSubmission: not epoch controller"
        );
        // 3b: epoch-start materialization of staged rankings is now pull-based. The
        // O(stagedVaults) apply loop has been removed from this critical path; staged
        // submissions are resolved lazily on read (getVaultSubmission), persisted O(1)
        // on the submit path (persist-on-overwrite), and drained off-path by the
        // permissionless, caller-bounded applyStagedSubmissions(maxToProcess).
        _initializeEpochProjects(epochId);
    }
    
    /**
     * @notice Get vault submission for an epoch
     * @dev Staged submissions targeting exactly `epochId` resolve lazily. Otherwise the vault's
     *      most recently persisted ranking (`lastSubmissionEpoch`) carries forward indefinitely
     *      until a new submission is persisted for a later epoch.
     */
    function getVaultSubmission(uint256 epochId, address vaultAddress) public view returns (uint256[] memory) {
        uint256[] memory submission = vaultSubmissions[epochId][vaultAddress];

        if (submission.length > 0) {
            return submission;
        }

        // Lazy resolution: a staged submission targeting exactly this epoch is the
        // canonical ranking for it, even before the bounded drain persists it.
        uint256[] memory lazyExact = _resolveStagedForEpoch(epochId, vaultAddress);
        if (lazyExact.length > 0) {
            return lazyExact;
        }

        if (!hasSubmitted[epochId][vaultAddress]) {
            uint256 lastEpoch = lastSubmissionEpoch[vaultAddress];
            if (lastEpoch != 0 && lastEpoch < epochId) {
                uint256[] memory last = vaultSubmissions[lastEpoch][vaultAddress];
                if (last.length > 0) {
                    return last;
                }
            }
        }

        return new uint256[](0);
    }

    /**
     * @notice Resolve a staged submission for an exact epoch, if it is valid for that
     *         epoch's registry. Returns an empty array when there is nothing to resolve.
     * @dev Stake-gating is intentionally not applied here: payout weight is proportional
     *      to stake, so a zero-stake vault's ranking contributes zero regardless.
     */
    function _resolveStagedForEpoch(uint256 epochId, address vaultAddress)
        internal
        view
        returns (uint256[] memory)
    {
        if (!hasStagedSubmission[vaultAddress] || stagedEpoch[vaultAddress] != epochId) {
            return new uint256[](0);
        }
        uint256[] memory staged = stagedSubmissions[vaultAddress];
        if (staged.length == 0 || staged.length != calculateWordCount(epochProjectCount(epochId))) {
            return new uint256[](0);
        }
        return staged;
    }

    /**
     * @notice Return a decoded ranking vote for a vault/project pair using this module's internal encoding.
     * @dev Makes the packed storage layout an implementation detail of the ranking module.
     */
    function getVaultRiskVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex
    ) external view returns (uint256 riskPct, bool submitted) {
        uint256 projectCount = epochProjectCount(epochId);
        if (projectCount == 0 || projectIndex >= projectCount) {
            return (0, false);
        }

        uint256[] memory packed = getVaultSubmission(epochId, vaultAddress);
        if (packed.length == 0) {
            return (0, false);
        }

        (uint256 percentageScaled, bool ok) = _decodeSubmissionValue(packed, projectIndex);
        if (!ok) {
            return (0, false);
        }

        return (percentageScaled / 10, true);
    }

    /**
     * @notice Backward-compatible getter: returns submission for user's vault (if set)
     */
    function getUserSubmission(uint256 epochId, address user) public view returns (uint256[] memory) {
        address vaultAddress = userVault[user];
        if (vaultAddress == address(0)) {
            return new uint256[](0);
        }
        return getVaultSubmission(epochId, vaultAddress);
    }

    /**
     * @notice Get user's staged submission (for next epoch)
     */
    function getStagedSubmission(address user) public view returns (uint256[] memory) {
        address vaultAddress = userVault[user];
        if (vaultAddress == address(0)) {
            return new uint256[](0);
        }
        return stagedSubmissions[vaultAddress];
    }

    /**
     * @notice Get the epoch ID a user's staged submission targets
     */
    function getStagedSubmissionEpoch(address user) external view returns (uint256) {
        address vaultAddress = userVault[user];
        if (vaultAddress == address(0)) {
            return 0;
        }
        return stagedEpoch[vaultAddress];
    }
    
    /**
     * @notice Add a project to the active epoch registry (admin only)
     * @param projectId Unique project identifier (bytes32)
     * @param name Human-readable project name
     */
    function addProject(bytes32 projectId, string memory name) external onlyOwner {
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "CompactRankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "CompactRankingSubmission: pending registry locked");
        uint256 index = _addPendingProject(targetEpoch, projectId, name, "");

        emit ProjectAdded(targetEpoch, index, projectId, name);
    }

    /**
     * @notice Add a project using the canonical oracle project root as the source of truth
     */
    function addOracleProject(string memory projectRoot, string memory name) external onlyOwner {
        bytes32 projectId = computeOracleProjectId(projectRoot);
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "CompactRankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "CompactRankingSubmission: pending registry locked");
        uint256 index = _addPendingProject(targetEpoch, projectId, name, projectRoot);

        emit ProjectAdded(targetEpoch, index, projectId, name);
        emit OracleProjectAdded(targetEpoch, index, projectId, projectRoot, name);
    }

    /**
     * @notice Remove a project from the active epoch registry (admin only)
     * @dev Affects current and future epochs only; past epochs are unchanged
     */
    function removeProject(bytes32 projectId) external onlyOwner {
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "CompactRankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "CompactRankingSubmission: pending registry locked");

        uint256 pendingIndexPlusOne = pendingProjectIndexPlusOne[targetEpoch][projectId];
        require(pendingIndexPlusOne > 0, "CompactRankingSubmission: project not found");
        uint256 projectIndex = pendingIndexPlusOne - 1;

        uint256 lastIndex = pendingProjectIds[targetEpoch].length - 1;
        if (projectIndex != lastIndex) {
            bytes32 movedProjectId = pendingProjectIds[targetEpoch][lastIndex];
            pendingProjectIds[targetEpoch][projectIndex] = movedProjectId;
            pendingProjectIndexPlusOne[targetEpoch][movedProjectId] = projectIndex + 1;
        }
        pendingProjectIds[targetEpoch].pop();

        delete pendingProjectNames[targetEpoch][projectId];
        delete pendingProjectRoots[targetEpoch][projectId];
        delete pendingProjectIndexPlusOne[targetEpoch][projectId];
        pendingProjectExists[targetEpoch][projectId] = false;

        emit ProjectRemoved(targetEpoch, projectIndex, projectId);
    }

    /**
     * @notice Recover if pending for `epochId` was never merged into `epochProjectIds[epochId]` (legacy bug: marker stored as 0 when active was 0).
     * @dev Resets the init latch for this epoch and runs merge once. Requires no committed projects for this epoch yet.
     */
    function ownerReconcilePendingIntoCommittedEpoch(uint256 epochId) external onlyOwner {
        require(pendingProjectIds[epochId].length > 0, "CompactRankingSubmission: no pending for epoch");
        require(epochProjectIds[epochId].length == 0 && _epochProjectCount[epochId] == 0, "CompactRankingSubmission: epoch has projects");
        epochProjectsInitialized[epochId] = false;
        _initializeEpochProjects(epochId);
    }

    /**
     * @notice Seed oracle projects directly into epoch 1's origin registry before activation.
     * @dev Call only while `getActiveEpoch() == 0` (before `activatePendingEpoch`). Chunk-appendable:
     *      may be called repeatedly to append bounded batches so large genesis sets stay under the
     *      block gas limit. Writes straight to the epoch-1 origin registry, so activation's
     *      `_initializeEpochProjects(1)` early-returns instead of performing an O(N) copy. Genesis
     *      projects intentionally emit no per-project event; the cache reads them via views.
     */
    function ownerBootstrapFirstEpochOracleProjects(
        string[] calldata oracleRoots,
        string[] calldata displayNames
    ) external onlyOwner {
        require(getActiveEpoch() == 0, "CompactRankingSubmission: active epoch must be 0");
        require(oracleRoots.length == displayNames.length, "CompactRankingSubmission: length mismatch");
        require(oracleRoots.length > 0, "CompactRankingSubmission: empty");
        require(!epochProjectsInitialized[1], "CompactRankingSubmission: first epoch already initialized");

        // Epoch 1 is its own registry origin; assign its version once on the first chunk.
        if (epochRegistryVersion[1] == 0) {
            currentRegistryVersion += 1;
            epochRegistryVersion[1] = currentRegistryVersion;
        }

        for (uint256 i = 0; i < oracleRoots.length; i++) {
            bytes32 projectId = computeOracleProjectId(oracleRoots[i]);
            require(epochProjectIndexPlusOne[1][projectId] == 0, "CompactRankingSubmission: project exists");
            uint256 index = _epochProjectCount[1];
            epochProjectIds[1].push(projectId);
            projectNames[1][projectId] = displayNames[i];
            projectRoots[1][projectId] = oracleRoots[i];
            epochProjectIndexPlusOne[1][projectId] = index + 1;
            _epochProjectCount[1] = index + 1;
        }

        emit FirstEpochOracleProjectsBootstrapped(oracleRoots.length);
    }

    /**
     * @notice Compute how many of a user's idle share-backed assets can be swept into
     *         the vault queue right now (0 when below the vault's minDeposit).
     * @dev External so _submitOrUpdateInternal can wrap all the vault reads in a single
     *      try/catch via a self-call; also usable by frontends to preview the sweep.
     */
    function getSweepableIdleAssets(address vaultAddress, address user) external view returns (uint256) {
        IVault targetVault = IVault(vaultAddress);
        address vaultOwner;
        try targetVault.owner() returns (address o) {
            vaultOwner = o;
        } catch {
            return 0;
        }
        if (user != vaultOwner) {
            return 0;
        }

        uint256 idle = targetVault.getUserDepositsPool();
        (uint256 minDeposit, , , , ) = targetVault.vaultParams();
        uint256 idleThreshold = minDeposit == 0 ? 1 : minDeposit;
        if (idle < idleThreshold) {
            return 0;
        }
        return idle;
    }

    function _rankingWiringId(IVault targetVault) internal view returns (bytes32) {
        bytes32 wiringId = targetVault.controllerToSleeve(address(epochController));
        if (wiringId == bytes32(0)) {
            wiringId = targetVault.defaultWiringId();
        }
        return wiringId;
    }

    /**
     * @notice Internal function to handle submission logic
     */
    function _submitOrUpdateInternal(uint256[] memory packed, address vaultAddress) internal {
        uint256 activeEpoch = getActiveEpoch();
        require(activeEpoch > 0, "CompactRankingSubmission: no active epoch");
        _initializeEpochProjects(activeEpoch);

        uint256 targetEpoch = activeEpoch + 1;
        uint256 projectCount = _getSubmissionProjectCount(activeEpoch, targetEpoch);
        require(projectCount > 0, "CompactRankingSubmission: no projects in epoch");
        
        // Calculate expected word count: ceil((projectCount * BITS_PER_PROJECT) / 256)
        uint256 expectedWords = (projectCount * BITS_PER_PROJECT + 255) / 256;
        require(packed.length == expectedWords, "CompactRankingSubmission: invalid packed length");

        // Enforce total percentage <= 100.0% (1000 scaled)
        uint256 totalPercentageScaled = 0;
        uint256 slotMask = (1 << BITS_PER_PROJECT) - 1;
        for (uint256 i = 0; i < projectCount; i++) {
            uint256 bitOffset = i * BITS_PER_PROJECT;
            uint256 wordIndex = bitOffset / 256;
            uint256 bitInWord = bitOffset % 256;
            uint256 packedValue;
            uint256 bitsRemaining = 256 - bitInWord;

            if (BITS_PER_PROJECT <= bitsRemaining) {
                packedValue = (packed[wordIndex] >> bitInWord) & slotMask;
            } else {
                uint256 lower = packed[wordIndex] >> bitInWord;
                uint256 upper = packed[wordIndex + 1] << bitsRemaining;
                packedValue = (lower | upper) & slotMask;
            }

            uint256 percentageScaled = packedValue;
            require(percentageScaled <= MAX_PERCENTAGE, "CompactRankingSubmission: percentage out of range");
            totalPercentageScaled += percentageScaled;
        }
        require(totalPercentageScaled <= 1000, "CompactRankingSubmission: total percentage exceeds 100");
        
        // Determine which vault to use and check stake requirement
        IVault targetVault = vault;
        if (vaultAddress != address(0)) {
            targetVault = IVault(vaultAddress);
        }
        
        uint256 queuedStake = 0;
        uint256 activatedStakePool = 0;
        bytes32 rankingWiringId = bytes32(0);
        
        // If vault is configured, enforce stake requirement
        if (address(targetVault) != address(0)) {
            address vaultOwner = targetVault.owner();
            require(msg.sender == vaultOwner, "CompactRankingSubmission: vault owner required");

            // Track user's vault if not already set
            if (userVault[msg.sender] == address(0)) {
                userVault[msg.sender] = address(targetVault);
            }

            rankingWiringId = _rankingWiringId(targetVault);
            
            // Check if user has stake queued for next epoch on this ranking stack's sleeve
            queuedStake = targetVault.sleeveQueuedAssets(rankingWiringId, msg.sender);
            activatedStakePool = targetVault.wiringActivatedStake(rankingWiringId);

            // Atomic sweep: queue idle share-backed assets into the matching universe sleeve.
            uint256 amountToQueue = 0;
            try this.getSweepableIdleAssets(address(targetVault), msg.sender) returns (uint256 idle) {
                amountToQueue = idle;
            } catch {}

            if (amountToQueue > 0) {
                try targetVault.queueToSleeveFor(msg.sender, rankingWiringId, amountToQueue) {
                    queuedStake += amountToQueue;
                } catch {
                    if (queuedStake == 0 && activatedStakePool == 0) {
                        revert("CompactRankingSubmission: cannot auto-queue stake. Queue stake first using vault.queueToSleeve()");
                    }
                }
            }

            // Final check: must have queued stake or activated stake when vault is configured
            require(
                queuedStake > 0 || activatedStakePool > 0,
                "CompactRankingSubmission: no stake available"
            );
        }
        
        // Stage submission for the next epoch (vault-scoped)
        address vaultKey = address(targetVault);
        // Persist-on-overwrite (3b): if a previously staged submission has already matured
        // (its target epoch started), persist it before overwriting the single staged slot
        // so it is not lost and remains available for the one-epoch carry-forward grace.
        _materializeMaturedStaged(vaultKey, activeEpoch);
        stagedSubmissions[vaultKey] = packed;
        hasStagedSubmission[vaultKey] = true;
        stagedEpoch[vaultKey] = targetEpoch;
        if (!stagedVaultExists[vaultKey]) {
            stagedVaults.push(vaultKey);
            stagedVaultExists[vaultKey] = true;
        }
        
        emit SubmissionUpdated(targetEpoch, msg.sender, address(targetVault), queuedStake);
    }
    
    /**
     * @notice Submit or update user's ranking submission for the active epoch
     * @param packed Packed submission data (uint256[] array)
     * @param vaultAddress Address of the vault to stake in (optional, uses stored vault if zero)
     * @dev packed array length must match expected word count for current project count
     * @dev Requires user to have stake queued for next epoch or available to queue
     * @dev Automatically queues stake for next epoch if user has unstaked assets
     */
    function submitOrUpdate(uint256[] memory packed, address vaultAddress) external {
        require(vaultAddress != address(0), "CompactRankingSubmission: vault required");
        _submitOrUpdateInternal(packed, vaultAddress);
    }
    
    /**
     * @notice Overload for backward compatibility (uses stored vault or default vault)
     */
    function submitOrUpdate(uint256[] memory) external pure {
        revert("CompactRankingSubmission: vault required");
    }
    
    /**
     * @notice Finalize an epoch, locking registry and submissions (admin only)
     */
    function finalizeEpoch() external onlyOwner {
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "CompactRankingSubmission: already finalized");
        
        epochFinalized[activeEpoch] = true;
        epochFinalizedAt[activeEpoch] = block.timestamp;
        
        uint256 projectCount = epochProjectCount(activeEpoch);
        
        emit EpochFinalized(activeEpoch, projectCount, block.timestamp);
    }

    /**
     * @notice Owner-only recovery hook to initialize projects and apply staged submissions
     * @dev Use if epoch start hook was missed or project registry was empty at start
     */
    function syncEpoch(uint256 epochId) external onlyOwner {
        _initializeEpochProjects(epochId);
        _applyStagedSubmissions(epochId);
        emit EpochSynced(epochId, epochProjectCount(epochId), stagedVaults.length);
    }
    
    /**
     * @notice Calculate expected word count for a given project count
     */
    function calculateWordCount(uint256 projectCount) public pure returns (uint256) {
        if (projectCount == 0) return 0;
        return (projectCount * BITS_PER_PROJECT + 255) / 256;
    }

    function _decodeSubmissionValue(
        uint256[] memory packed,
        uint256 projectIndex
    ) internal pure returns (uint256 percentageScaled, bool ok) {
        uint256 bitOffset = projectIndex * BITS_PER_PROJECT;
        uint256 wordIndex = bitOffset / 256;
        uint256 bitInWord = bitOffset % 256;
        if (wordIndex >= packed.length) {
            return (0, false);
        }

        uint256 extracted;
        uint256 bitsRemaining = 256 - bitInWord;
        if (bitsRemaining >= BITS_PER_PROJECT) {
            extracted = (packed[wordIndex] >> bitInWord) & ((uint256(1) << BITS_PER_PROJECT) - 1);
        } else {
            if (wordIndex + 1 >= packed.length) {
                return (0, false);
            }
            uint256 firstPart = (packed[wordIndex] >> bitInWord) & ((uint256(1) << bitsRemaining) - 1);
            uint256 secondPart =
                (packed[wordIndex + 1] & ((uint256(1) << (BITS_PER_PROJECT - bitsRemaining)) - 1)) << bitsRemaining;
            extracted = firstPart | secondPart;
        }

        return (extracted, true);
    }

    /**
     * @notice Permissionless, caller-bounded drain of matured staged submissions.
     * @param maxToProcess Maximum number of staged vaults to process this call.
     * @return processed Number of staged vaults persisted/cleared this call.
     * @dev Off the epoch-start critical path: reads already resolve staged submissions
     *      lazily, so this only persists storage and performs zero-stake cleanup. Anyone
     *      may call it; bounding by maxToProcess keeps per-call gas O(maxToProcess).
     */
    function applyStagedSubmissions(uint256 maxToProcess) external returns (uint256 processed) {
        uint256 activeEpoch = getActiveEpoch();
        uint256 i = 0;
        while (i < stagedVaults.length && processed < maxToProcess) {
            address vaultAddress = stagedVaults[i];
            if (!hasStagedSubmission[vaultAddress] || stagedEpoch[vaultAddress] == 0) {
                _removeStagedVaultAt(i);
                continue;
            }
            if (stagedEpoch[vaultAddress] > activeEpoch) {
                // Not matured yet (targets a future epoch); leave it staged.
                i++;
                continue;
            }
            _applyMaturedStaged(vaultAddress, stagedEpoch[vaultAddress]);
            _removeStagedVaultAt(i);
            processed++;
        }
    }

    /**
     * @notice Persist a single matured staged submission into its target epoch, applying
     *         the zero-stake drop. Clears the staged slot (membership handled by caller).
     */
    function _applyMaturedStaged(address vaultAddress, uint256 epochId) internal {
        IVault targetVault = IVault(vaultAddress);
        bytes32 rankingWiringId = _rankingWiringId(targetVault);
        // VULN-078: a malicious or broken staged vault must not be able to revert these
        // external reads and brick the whole drain (applyStagedSubmissions / owner syncEpoch).
        // Read defensively; on any revert, evict the staged entry and skip it.
        uint256 activatedStake;
        try targetVault.wiringActivatedStake(rankingWiringId) returns (uint256 asp) {
            activatedStake = asp;
        } catch {
            _clearStagedSlot(vaultAddress);
            return;
        }
        if (activatedStake == 0) {
            address vaultOwner;
            try targetVault.owner() returns (address o) {
                vaultOwner = o;
            } catch {
                _clearStagedSlot(vaultAddress);
                return;
            }
            uint256 ownerQueued;
            try targetVault.sleeveQueuedAssets(rankingWiringId, vaultOwner) returns (uint256 q) {
                ownerQueued = q;
            } catch {
                _clearStagedSlot(vaultAddress);
                return;
            }
            if (ownerQueued == 0) {
                hasSubmitted[epochId][vaultAddress] = true;
                _clearStagedSlot(vaultAddress);
                return;
            }
        }

        uint256[] storage staged = stagedSubmissions[vaultAddress];
        uint256 expectedWords = calculateWordCount(epochProjectCount(epochId));
        if (
            staged.length > 0 &&
            staged.length == expectedWords &&
            vaultSubmissions[epochId][vaultAddress].length == 0
        ) {
            vaultSubmissions[epochId][vaultAddress] = staged;
            _markSubmissionPersisted(vaultAddress, epochId);
        }
        _clearStagedSlot(vaultAddress);
    }

    function _markSubmissionPersisted(address vaultAddress, uint256 epochId) internal {
        hasSubmitted[epochId][vaultAddress] = true;
        lastSubmissionEpoch[vaultAddress] = epochId;
    }

    /**
     * @notice Persist a vault's staged submission into its target epoch when that epoch has
     *         already started, then clear the staged slot. Used by persist-on-overwrite.
     * @dev Keeps the vault in the stagedVaults membership array; the caller re-stages.
     */
    function _materializeMaturedStaged(address vaultKey, uint256 activeEpoch) internal {
        if (!hasStagedSubmission[vaultKey]) {
            return;
        }
        uint256 stEpoch = stagedEpoch[vaultKey];
        if (stEpoch == 0 || stEpoch > activeEpoch) {
            return;
        }
        uint256[] storage staged = stagedSubmissions[vaultKey];
        if (
            staged.length > 0 &&
            staged.length == calculateWordCount(epochProjectCount(stEpoch)) &&
            vaultSubmissions[stEpoch][vaultKey].length == 0
        ) {
            vaultSubmissions[stEpoch][vaultKey] = staged;
            _markSubmissionPersisted(vaultKey, stEpoch);
        }
        _clearStagedSlot(vaultKey);
    }

    /// @dev Clears the staged submission data for a vault (not its stagedVaults membership).
    function _clearStagedSlot(address vaultAddress) internal {
        delete stagedSubmissions[vaultAddress];
        hasStagedSubmission[vaultAddress] = false;
        stagedEpoch[vaultAddress] = 0;
    }

    /// @dev Swap-pop a vault out of the stagedVaults membership array.
    function _removeStagedVaultAt(uint256 index) internal {
        uint256 last = stagedVaults.length - 1;
        address removed = stagedVaults[index];
        if (index != last) {
            stagedVaults[index] = stagedVaults[last];
        }
        stagedVaults.pop();
        stagedVaultExists[removed] = false;
    }

    function _applyStagedSubmissions(uint256 epochId) internal {
        if (stagedVaults.length == 0) {
            return;
        }

        uint256 projectCount = epochProjectCount(epochId);
        uint256 expectedWords = (projectCount * BITS_PER_PROJECT + 255) / 256;
        address[] memory remaining = new address[](stagedVaults.length);
        uint256 remainingCount = 0;

        for (uint256 i = 0; i < stagedVaults.length; i++) {
            address vaultAddress = stagedVaults[i];
            uint256[] storage staged = stagedSubmissions[vaultAddress];

            if (staged.length == 0) {
                stagedVaultExists[vaultAddress] = false;
                hasStagedSubmission[vaultAddress] = false;
                continue;
            }

            if (stagedEpoch[vaultAddress] != epochId) {
                remaining[remainingCount] = vaultAddress;
                remainingCount++;
                continue;
            }

            IVault targetVault = IVault(vaultAddress);
            bytes32 rankingWiringId = _rankingWiringId(targetVault);
            // VULN-089: a malicious or broken staged vault must not be able to revert these
            // external reads and brick the whole owner syncEpoch drain. Read defensively and,
            // on any revert, evict the staged entry and skip it (mirrors _applyMaturedStaged).
            uint256 activatedStakePool;
            try targetVault.wiringActivatedStake(rankingWiringId) returns (uint256 asp) {
                activatedStakePool = asp;
            } catch {
                _clearStagedSlot(vaultAddress);
                stagedVaultExists[vaultAddress] = false;
                continue;
            }
            if (activatedStakePool == 0) {
                address vaultOwner;
                try targetVault.owner() returns (address o) {
                    vaultOwner = o;
                } catch {
                    _clearStagedSlot(vaultAddress);
                    stagedVaultExists[vaultAddress] = false;
                    continue;
                }
                uint256 queuedStake;
                try targetVault.sleeveQueuedAssets(rankingWiringId, vaultOwner) returns (uint256 q) {
                    queuedStake = q;
                } catch {
                    _clearStagedSlot(vaultAddress);
                    stagedVaultExists[vaultAddress] = false;
                    continue;
                }
                if (queuedStake == 0) {
                    hasSubmitted[epochId][vaultAddress] = true;
                    _clearStagedSlot(vaultAddress);
                    stagedVaultExists[vaultAddress] = false;
                    continue;
                }
            }

            if (staged.length != expectedWords) {
                remaining[remainingCount] = vaultAddress;
                remainingCount++;
                continue;
            }

            if (vaultSubmissions[epochId][vaultAddress].length == 0) {
                vaultSubmissions[epochId][vaultAddress] = staged;
                _markSubmissionPersisted(vaultAddress, epochId);
            }

            delete stagedSubmissions[vaultAddress];
            hasStagedSubmission[vaultAddress] = false;
            stagedEpoch[vaultAddress] = 0;
            stagedVaultExists[vaultAddress] = false;
        }

        delete stagedVaults;
        for (uint256 i = 0; i < remainingCount; i++) {
            stagedVaults.push(remaining[i]);
            stagedVaultExists[remaining[i]] = true;
        }
    }

    function _initializeEpochProjects(uint256 epochId) internal {
        if (epochProjectsInitialized[epochId]) {
            return;
        }

        if (_epochProjectCount[epochId] > 0) {
            epochProjectsInitialized[epochId] = true;
            return;
        }

        if (epochId == 0) {
            epochProjectsInitialized[epochId] = true;
            return;
        }

        // Include pendingProjectIds.length for legacy deployments that stored marker 0 while active was 0.
        if (pendingRegistryCreatedEpoch[epochId] > 0 || pendingProjectIds[epochId].length > 0) {
            bytes32[] storage pendingIds = pendingProjectIds[epochId];
            for (uint256 i = 0; i < pendingIds.length; i++) {
                bytes32 projectId = pendingIds[i];
                epochProjectIds[epochId].push(projectId);
                projectNames[epochId][projectId] = pendingProjectNames[epochId][projectId];
                projectRoots[epochId][projectId] = pendingProjectRoots[epochId][projectId];
                epochProjectIndexPlusOne[epochId][projectId] = _epochProjectCount[epochId] + 1;
                _epochProjectCount[epochId]++;
            }
            _clearPendingRegistry(epochId);
            // New/changed set: this epoch is an origin holding its own registry version.
            currentRegistryVersion += 1;
            epochRegistryVersion[epochId] = currentRegistryVersion;
            epochProjectsInitialized[epochId] = true;
            emit EpochProjectsInitialized(epochId, _epochProjectCount[epochId]);
            return;
        }

        // No pending changes: carry the previous registry forward BY REFERENCE
        // (no per-epoch recopy). Find the nearest origin epoch that physically stores a set.
        uint256 sourceEpoch = epochId - 1;
        while (sourceEpoch > 0 && epochProjectIds[sourceEpoch].length == 0) {
            sourceEpoch--;
        }

        if (epochProjectIds[sourceEpoch].length == 0) {
            epochProjectsInitialized[epochId] = true;
            emit EpochProjectsInitialized(epochId, 0);
            return;
        }

        // Redirect reads for this epoch to the source origin and inherit its version.
        epochRegistrySource[epochId] = sourceEpoch;
        uint256 inheritedVersion = epochRegistryVersion[sourceEpoch];
        if (inheritedVersion == 0) {
            // Legacy source without a version: assign one and backfill the source.
            currentRegistryVersion += 1;
            inheritedVersion = currentRegistryVersion;
            epochRegistryVersion[sourceEpoch] = inheritedVersion;
        }
        epochRegistryVersion[epochId] = inheritedVersion;

        epochProjectsInitialized[epochId] = true;
        emit EpochProjectsInitialized(epochId, _epochProjectCount[sourceEpoch]);
    }

    function _getSubmissionProjectCount(uint256 activeEpoch, uint256 targetEpoch) internal view returns (uint256) {
        if (pendingRegistryCreatedEpoch[targetEpoch] > 0 || pendingProjectIds[targetEpoch].length > 0) {
            return pendingProjectIds[targetEpoch].length;
        }
        return epochProjectCount(activeEpoch);
    }

    function _ensurePendingRegistry(uint256 targetEpoch, uint256 activeEpoch) internal {
        if (pendingRegistryCreatedEpoch[targetEpoch] == 0) {
            pendingRegistryCreatedEpoch[targetEpoch] = activeEpoch + 1;
            _initializeEpochProjects(activeEpoch);
            // Snapshot from the active epoch's resolved (origin) registry, since a carried
            // active epoch holds no physical copy of its own.
            uint256 srcEpoch = _registryEpoch(activeEpoch);
            bytes32[] storage activeProjects = epochProjectIds[srcEpoch];
            for (uint256 i = 0; i < activeProjects.length; i++) {
                bytes32 projectId = activeProjects[i];
                pendingProjectIds[targetEpoch].push(projectId);
                pendingProjectNames[targetEpoch][projectId] = projectNames[srcEpoch][projectId];
                pendingProjectRoots[targetEpoch][projectId] = projectRoots[srcEpoch][projectId];
                pendingProjectExists[targetEpoch][projectId] = true;
                pendingProjectIndexPlusOne[targetEpoch][projectId] = i + 1;
            }
        }
    }

    function _clearPendingRegistry(uint256 targetEpoch) internal {
        bytes32[] storage pendingIds = pendingProjectIds[targetEpoch];
        for (uint256 i = 0; i < pendingIds.length; i++) {
            bytes32 projectId = pendingIds[i];
            delete pendingProjectNames[targetEpoch][projectId];
            delete pendingProjectRoots[targetEpoch][projectId];
            delete pendingProjectIndexPlusOne[targetEpoch][projectId];
            pendingProjectExists[targetEpoch][projectId] = false;
        }
        delete pendingProjectIds[targetEpoch];
        pendingRegistryCreatedEpoch[targetEpoch] = 0;
    }

    function _addPendingProject(
        uint256 targetEpoch,
        bytes32 projectId,
        string memory name,
        string memory projectRoot
    ) internal returns (uint256 index) {
        require(!pendingProjectExists[targetEpoch][projectId], "CompactRankingSubmission: project exists");

        pendingProjectIds[targetEpoch].push(projectId);
        pendingProjectNames[targetEpoch][projectId] = name;
        pendingProjectRoots[targetEpoch][projectId] = projectRoot;
        pendingProjectExists[targetEpoch][projectId] = true;
        index = pendingProjectIds[targetEpoch].length - 1;
        pendingProjectIndexPlusOne[targetEpoch][projectId] = index + 1;
    }

    function _isPendingRegistryLocked(uint256 targetEpoch, uint256 currentEpoch) internal view returns (bool) {
        uint256 marker = pendingRegistryCreatedEpoch[targetEpoch];
        if (marker == 0) {
            return false;
        }
        uint256 createdAtActive = marker - 1;
        return currentEpoch > createdAtActive;
    }

    function _getPendingEpochView() internal view returns (uint256) {
        uint256 currentEpoch = getActiveEpoch();
        uint256 submitTarget = currentEpoch + 1;
        if (pendingRegistryCreatedEpoch[submitTarget] > 0 || pendingProjectIds[submitTarget].length > 0) {
            return submitTarget;
        }
        return currentEpoch + 2;
    }
}
