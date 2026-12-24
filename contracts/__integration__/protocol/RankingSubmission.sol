// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/IRankingModule.sol";
import "./interfaces/IRankingEpochHook.sol";
import "./interfaces/IEpochController.sol";

interface IVault {
    function queuedAssets(address user) external view returns (uint256);
    function activatedStakePool() external view returns (uint256);
    function getUserDepositsPool() external view returns (uint256);
    function queueExistingDeposit(uint256 assets) external;
    function queueExistingDepositFor(address user, uint256 assets) external;
    function balanceOf(address user) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function owner() external view returns (address);
}

/**
 * @title RankingSubmission
 * @notice Manages epoch-based project rankings with user submissions
 * @dev Stores security scores (0-4) and risk percentages (0-999) per project per epoch
 * @dev Requires stake for ranking submissions and queues stake for next epoch
 */
contract RankingSubmission is Ownable, IRankingModule, IRankingEpochHook {
    // Reference to EpochController for epoch management
    IEpochController public epochController;
    
    // Reference to Vault for stake management
    IVault public vault;
    
    // Project registry per epoch (append-only)
    mapping(uint256 => bytes32[]) public epochProjectIds;
    mapping(uint256 => mapping(bytes32 => string)) public projectNames; // epoch => projectId => name
    mapping(uint256 => mapping(bytes32 => string)) public projectRoots; // epoch => projectId => oracle project root
    mapping(uint256 => mapping(bytes32 => uint256)) private epochProjectIndexPlusOne;
    mapping(uint256 => uint256) public epochProjectCount;
    mapping(uint256 => bool) public epochProjectsInitialized;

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
    
    // Finalization status per epoch
    mapping(uint256 => bool) public epochFinalized;
    mapping(uint256 => uint256) public epochFinalizedAt; // timestamp
    
    // Packing format: 13 bits per project
    // Bits 0-2: Security score (0-4)
    // Bits 3-12: Risk percentage (0-999, representing 0-100%)
    uint256 public constant CODEC_VERSION = 1;
    uint256 public constant BITS_PER_PROJECT = 13;
    uint256 public constant SCORE_BITS = 3;
    uint256 public constant PERCENTAGE_BITS = 10;
    uint256 public constant MAX_SCORE = 4;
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

    /// @notice Optional IRankingModule adapter allowed to call onEpochStart (forwarding from EpochController wiring).
    address public epochSyncDelegate;
    
    constructor(address _epochController) Ownable() {
        require(_epochController != address(0), "RankingSubmission: invalid EpochController");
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
        require(_vault != address(0), "RankingSubmission: invalid vault");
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
     * @notice Get project registry for an epoch
     */
    function getEpochProjectIds(uint256 epochId) public view returns (bytes32[] memory) {
        return epochProjectIds[epochId];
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
        return projectNames[epochId][projectId];
    }

    /**
     * @notice Get oracle project root metadata for a specific epoch and project ID
     */
    function getProjectRoot(uint256 epochId, bytes32 projectId) public view returns (string memory) {
        return projectRoots[epochId][projectId];
    }

    /**
     * @notice Deterministically derive the project key used by oracle-linked flows
     */
    function computeOracleProjectId(string memory projectRoot) public pure returns (bytes32) {
        require(bytes(projectRoot).length > 0, "RankingSubmission: empty project root");
        return keccak256(bytes(projectRoot));
    }

    /**
     * @notice Resolve a project ID to the current index used in packed submissions
     */
    function getProjectIndex(uint256 epochId, bytes32 projectId) public view returns (uint256) {
        uint256 indexPlusOne = epochProjectIndexPlusOne[epochId][projectId];
        require(indexPlusOne > 0, "RankingSubmission: project not found");
        return indexPlusOne - 1;
    }

    /**
     * @notice Initialize project registry for an epoch by copying from previous epoch
     * @dev Idempotent; safe to call multiple times
     */
    function onEpochStart(uint256 epochId) external override(IRankingEpochHook, IRankingModule) {
        require(
            msg.sender == address(epochController) || (epochSyncDelegate != address(0) && msg.sender == epochSyncDelegate),
            "RankingSubmission: not epoch controller"
        );
        _initializeEpochProjects(epochId);
        _applyStagedSubmissions(epochId);
    }
    
    /**
     * @notice Get vault submission for an epoch
     * @dev If no submission exists for the requested epoch, checks previous epoch
     * @dev Rankings continue to subsequent epochs if not modified
     */
    function getVaultSubmission(uint256 epochId, address vaultAddress) public view returns (uint256[] memory) {
        uint256[] memory submission = vaultSubmissions[epochId][vaultAddress];

        if (submission.length > 0) {
            return submission;
        }

        if (epochId > 0) {
            uint256 previousEpoch = epochId - 1;
            uint256[] memory previousSubmission = vaultSubmissions[previousEpoch][vaultAddress];
            if (previousSubmission.length > 0 && hasSubmitted[previousEpoch][vaultAddress] && !hasSubmitted[epochId][vaultAddress]) {
                return previousSubmission;
            }
        }

        return new uint256[](0);
    }

    /**
     * @notice Return a decoded ranking vote for a vault/project pair using this module's internal encoding.
     * @dev Makes the packed storage layout an implementation detail of the ranking module.
     */
    function getVaultRiskVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex
    ) external view returns (uint256 riskPct, uint256 stars, bool submitted) {
        uint256 projectCount = epochProjectCount[epochId];
        if (projectCount == 0 || projectIndex >= projectCount) {
            return (0, 0, false);
        }

        uint256[] memory packed = getVaultSubmission(epochId, vaultAddress);
        if (packed.length == 0) {
            return (0, 0, false);
        }

        (uint256 score, uint256 percentageScaled, bool ok) = _decodeSubmissionValue(packed, projectIndex);
        if (!ok) {
            return (0, 0, false);
        }

        return (percentageScaled / 10, score, true);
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
        require(!epochFinalized[activeEpoch], "RankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "RankingSubmission: pending registry locked");
        uint256 index = _addPendingProject(targetEpoch, projectId, name, "");

        emit ProjectAdded(targetEpoch, index, projectId, name);
    }

    /**
     * @notice Add a project using the canonical oracle project root as the source of truth
     */
    function addOracleProject(string memory projectRoot, string memory name) external onlyOwner {
        bytes32 projectId = computeOracleProjectId(projectRoot);
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "RankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "RankingSubmission: pending registry locked");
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
        require(!epochFinalized[activeEpoch], "RankingSubmission: epoch finalized");
        uint256 targetEpoch = activeEpoch + 2;
        _ensurePendingRegistry(targetEpoch, activeEpoch);
        require(!_isPendingRegistryLocked(targetEpoch, activeEpoch), "RankingSubmission: pending registry locked");

        uint256 pendingIndexPlusOne = pendingProjectIndexPlusOne[targetEpoch][projectId];
        require(pendingIndexPlusOne > 0, "RankingSubmission: project not found");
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
        require(pendingProjectIds[epochId].length > 0, "RankingSubmission: no pending for epoch");
        require(epochProjectIds[epochId].length == 0 && epochProjectCount[epochId] == 0, "RankingSubmission: epoch has projects");
        epochProjectsInitialized[epochId] = false;
        _initializeEpochProjects(epochId);
    }

    /**
     * @notice Stage oracle projects into pending bucket 1 so they merge into the registry when epoch 1 starts.
     * @dev Call only while `getActiveEpoch() == 0` (before `activatePendingEpoch`). One-shot; repeats revert if bucket 1 is non-empty.
     */
    function ownerBootstrapFirstEpochOracleProjects(
        string[] calldata oracleRoots,
        string[] calldata displayNames
    ) external onlyOwner {
        require(getActiveEpoch() == 0, "RankingSubmission: active epoch must be 0");
        require(oracleRoots.length == displayNames.length, "RankingSubmission: length mismatch");
        require(oracleRoots.length > 0, "RankingSubmission: empty");
        require(pendingProjectIds[1].length == 0, "RankingSubmission: first epoch pending exists");

        if (pendingRegistryCreatedEpoch[1] == 0) {
            pendingRegistryCreatedEpoch[1] = 1;
        }

        for (uint256 i = 0; i < oracleRoots.length; i++) {
            bytes32 projectId = computeOracleProjectId(oracleRoots[i]);
            _addPendingProject(1, projectId, displayNames[i], oracleRoots[i]);
        }

        emit FirstEpochOracleProjectsBootstrapped(oracleRoots.length);
    }

    /**
     * @notice Internal function to handle submission logic
     */
    function _submitOrUpdateInternal(uint256[] memory packed, address vaultAddress) internal {
        uint256 activeEpoch = getActiveEpoch();
        require(activeEpoch > 0, "RankingSubmission: no active epoch");
        _initializeEpochProjects(activeEpoch);

        uint256 targetEpoch = activeEpoch + 1;
        uint256 projectCount = _getSubmissionProjectCount(activeEpoch, targetEpoch);
        require(projectCount > 0, "RankingSubmission: no projects in epoch");
        
        // Calculate expected word count: ceil((projectCount * 13) / 256)
        uint256 expectedWords = (projectCount * BITS_PER_PROJECT + 255) / 256;
        require(packed.length == expectedWords, "RankingSubmission: invalid packed length");

        // Enforce total percentage <= 100.0% (1000 scaled)
        uint256 totalPercentageScaled = 0;
        uint256 projectMask = (1 << BITS_PER_PROJECT) - 1;
        uint256 percentageMask = (1 << PERCENTAGE_BITS) - 1;
        for (uint256 i = 0; i < projectCount; i++) {
            uint256 bitOffset = i * BITS_PER_PROJECT;
            uint256 wordIndex = bitOffset / 256;
            uint256 bitInWord = bitOffset % 256;
            uint256 packedValue;
            uint256 bitsRemaining = 256 - bitInWord;

            if (BITS_PER_PROJECT <= bitsRemaining) {
                packedValue = (packed[wordIndex] >> bitInWord) & projectMask;
            } else {
                uint256 lower = packed[wordIndex] >> bitInWord;
                uint256 upper = packed[wordIndex + 1] << bitsRemaining;
                packedValue = (lower | upper) & projectMask;
            }

            uint256 percentageScaled = (packedValue >> SCORE_BITS) & percentageMask;
            totalPercentageScaled += percentageScaled;
        }
        require(totalPercentageScaled <= 1000, "RankingSubmission: total percentage exceeds 100");
        
        // Determine which vault to use and check stake requirement
        IVault targetVault = vault;
        if (vaultAddress != address(0)) {
            targetVault = IVault(vaultAddress);
        }
        
        uint256 queuedStake = 0;
        uint256 activatedStakePool = 0;
        
        // If vault is configured, enforce stake requirement
        if (address(targetVault) != address(0)) {
            address vaultOwner = targetVault.owner();
            require(msg.sender == vaultOwner, "RankingSubmission: vault owner required");

            // Track user's vault if not already set
            if (userVault[msg.sender] == address(0)) {
                userVault[msg.sender] = address(targetVault);
            }
            
            // Check if user has stake queued for next epoch
            queuedStake = targetVault.queuedAssets(msg.sender);
            activatedStakePool = targetVault.activatedStakePool();
            
            // If no stake queued AND no activated stake, try to automatically queue stake
            if (queuedStake == 0 && activatedStakePool == 0) {
                // Get user's share balance to determine their stake
                uint256 userShares = targetVault.balanceOf(msg.sender);
                require(userShares > 0, "RankingSubmission: no stake available");
                
                // Get available assets in the pool
                uint256 availablePool = targetVault.getUserDepositsPool();
                require(availablePool > 0, "RankingSubmission: no assets available in pool");
                
                // Convert user's shares to assets to estimate their stake
                uint256 userAssetsEstimate = targetVault.convertToAssets(userShares);
                
                // Queue the minimum of: user's estimated assets or available pool
                uint256 amountToQueue = userAssetsEstimate < availablePool ? userAssetsEstimate : availablePool;
                
                // Ensure we meet minimum deposit requirement
                if (amountToQueue > 0) {
                    try targetVault.queueExistingDepositFor(msg.sender, amountToQueue) {
                        queuedStake = amountToQueue;
                    } catch {
                        // If automatic queuing fails, require user to queue manually
                        revert("RankingSubmission: cannot auto-queue stake. Queue stake first using vault.queueExistingDeposit()");
                    }
                } else {
                    revert("RankingSubmission: insufficient stake to queue");
                }
            }
            
            // Final check: must have queued stake or activated stake when vault is configured
            require(
                queuedStake > 0 || activatedStakePool > 0,
                "RankingSubmission: no stake available"
            );
        }
        
        // Stage submission for the next epoch (vault-scoped)
        address vaultKey = address(targetVault);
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
        require(vaultAddress != address(0), "RankingSubmission: vault required");
        _submitOrUpdateInternal(packed, vaultAddress);
    }
    
    /**
     * @notice Overload for backward compatibility (uses stored vault or default vault)
     */
    function submitOrUpdate(uint256[] memory) external pure {
        revert("RankingSubmission: vault required");
    }
    
    /**
     * @notice Finalize an epoch, locking registry and submissions (admin only)
     */
    function finalizeEpoch() external onlyOwner {
        uint256 activeEpoch = getActiveEpoch();
        require(!epochFinalized[activeEpoch], "RankingSubmission: already finalized");
        
        epochFinalized[activeEpoch] = true;
        epochFinalizedAt[activeEpoch] = block.timestamp;
        
        uint256 projectCount = epochProjectCount[activeEpoch];
        
        emit EpochFinalized(activeEpoch, projectCount, block.timestamp);
    }

    /**
     * @notice Owner-only recovery hook to initialize projects and apply staged submissions
     * @dev Use if epoch start hook was missed or project registry was empty at start
     */
    function syncEpoch(uint256 epochId) external onlyOwner {
        _initializeEpochProjects(epochId);
        _applyStagedSubmissions(epochId);
        emit EpochSynced(epochId, epochProjectCount[epochId], stagedVaults.length);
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
    ) internal pure returns (uint256 score, uint256 percentageScaled, bool ok) {
        uint256 bitOffset = projectIndex * BITS_PER_PROJECT;
        uint256 wordIndex = bitOffset / 256;
        uint256 bitInWord = bitOffset % 256;
        if (wordIndex >= packed.length) {
            return (0, 0, false);
        }

        uint256 extracted;
        uint256 bitsRemaining = 256 - bitInWord;
        if (bitsRemaining >= BITS_PER_PROJECT) {
            extracted = (packed[wordIndex] >> bitInWord) & ((uint256(1) << BITS_PER_PROJECT) - 1);
        } else {
            if (wordIndex + 1 >= packed.length) {
                return (0, 0, false);
            }
            uint256 firstPart = (packed[wordIndex] >> bitInWord) & ((uint256(1) << bitsRemaining) - 1);
            uint256 secondPart =
                (packed[wordIndex + 1] & ((uint256(1) << (BITS_PER_PROJECT - bitsRemaining)) - 1)) << bitsRemaining;
            extracted = firstPart | secondPart;
        }

        score = extracted & ((uint256(1) << SCORE_BITS) - 1);
        percentageScaled = (extracted >> SCORE_BITS) & ((uint256(1) << PERCENTAGE_BITS) - 1);
        return (score, percentageScaled, true);
    }

    function _applyStagedSubmissions(uint256 epochId) internal {
        if (stagedVaults.length == 0) {
            return;
        }

        uint256 projectCount = epochProjectCount[epochId];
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
            uint256 activatedStakePool = targetVault.activatedStakePool();
            if (activatedStakePool == 0) {
                address vaultOwner = targetVault.owner();
                uint256 queuedStake = targetVault.queuedAssets(vaultOwner);
                if (queuedStake == 0) {
                    hasSubmitted[epochId][vaultAddress] = true;
                    delete stagedSubmissions[vaultAddress];
                    hasStagedSubmission[vaultAddress] = false;
                    stagedEpoch[vaultAddress] = 0;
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
                hasSubmitted[epochId][vaultAddress] = true;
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

        if (epochProjectCount[epochId] > 0) {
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
                epochProjectIndexPlusOne[epochId][projectId] = epochProjectCount[epochId] + 1;
                epochProjectCount[epochId]++;
            }
            _clearPendingRegistry(epochId);
            epochProjectsInitialized[epochId] = true;
            emit EpochProjectsInitialized(epochId, epochProjectCount[epochId]);
            return;
        }

        uint256 sourceEpoch = epochId - 1;
        while (sourceEpoch > 0 && epochProjectIds[sourceEpoch].length == 0) {
            sourceEpoch--;
        }

        bytes32[] storage sourceProjects = epochProjectIds[sourceEpoch];
        if (sourceProjects.length == 0) {
            epochProjectsInitialized[epochId] = true;
            emit EpochProjectsInitialized(epochId, 0);
            return;
        }

        for (uint256 i = 0; i < sourceProjects.length; i++) {
            bytes32 projectId = sourceProjects[i];
            epochProjectIds[epochId].push(projectId);
            projectNames[epochId][projectId] = projectNames[sourceEpoch][projectId];
            projectRoots[epochId][projectId] = projectRoots[sourceEpoch][projectId];
            epochProjectIndexPlusOne[epochId][projectId] = epochProjectCount[epochId] + 1;
            epochProjectCount[epochId]++;
        }

        epochProjectsInitialized[epochId] = true;
        emit EpochProjectsInitialized(epochId, epochProjectCount[epochId]);
    }

    function _getSubmissionProjectCount(uint256 activeEpoch, uint256 targetEpoch) internal view returns (uint256) {
        if (pendingRegistryCreatedEpoch[targetEpoch] > 0 || pendingProjectIds[targetEpoch].length > 0) {
            return pendingProjectIds[targetEpoch].length;
        }
        return epochProjectCount[activeEpoch];
    }

    function _ensurePendingRegistry(uint256 targetEpoch, uint256 activeEpoch) internal {
        if (pendingRegistryCreatedEpoch[targetEpoch] == 0) {
            pendingRegistryCreatedEpoch[targetEpoch] = activeEpoch + 1;
            _initializeEpochProjects(activeEpoch);
            bytes32[] storage activeProjects = epochProjectIds[activeEpoch];
            for (uint256 i = 0; i < activeProjects.length; i++) {
                bytes32 projectId = activeProjects[i];
                pendingProjectIds[targetEpoch].push(projectId);
                pendingProjectNames[targetEpoch][projectId] = projectNames[activeEpoch][projectId];
                pendingProjectRoots[targetEpoch][projectId] = projectRoots[activeEpoch][projectId];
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
        require(!pendingProjectExists[targetEpoch][projectId], "RankingSubmission: project exists");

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
