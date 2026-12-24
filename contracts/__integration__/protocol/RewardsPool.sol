// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./EpochController.sol";
import "./interfaces/IRewardsPool.sol";

interface IPullRewardVault {
    function getEpochEndStake(uint256 epochId) external view returns (uint256);
    function onRewardsReceived(uint256 epochId, uint256 amount) external;
    function reportsToAccumulator() external view returns (bool);
}

/**
 * @title RewardsPool
 * @notice Governance-controlled pool for funding epoch rewards
 * @dev Manages proportional reward distribution to vaults at epoch boundaries
 */
contract RewardsPool is Ownable, ReentrancyGuard, IRewardsPool {
    using SafeERC20 for IERC20;
    
    IERC20 public immutable rewardToken;
    EpochController public immutable epochController;
    
    // Proportional distribution (split by staked balance)
    mapping(uint256 => bool) public proportionalDistributionEnabled; // epochId => enabled
    mapping(uint256 => uint256) public proportionalRewardPot; // epochId => total pot amount
    
    // Risk event payout recipient (EpochManager)
    address public riskEventPayoutRecipient;

    /// @notice When true, epoch start triggers automatic risk funding for risk epoch (newEpochId - 2) from pool balance bps.
    bool public automaticRiskFundingEnabled;
    /// @notice Portion of current RewardsPool balance to send (basis points, 10_000 = 100%).
    uint256 public riskAutoFundingBps;
    /// @notice If non-zero, skip automatic draw when computed amount is below this (wei).
    uint256 public riskAutoFundingMinAmount;
    /// @notice If non-zero, cap automatic draw at this amount (wei).
    uint256 public riskAutoFundingMaxAmount;
    /// @notice Automatic bps funding runs at most once per risk epoch id (independent of manual owner payouts).
    mapping(uint256 => bool) public automaticRiskFundingCompleted;

    /// @notice Monotonic default base-yield pot (wei) used to auto-seed unset epoch pots at epoch start.
    uint256 public defaultBaseYieldPot;
    /// @notice When true, epoch start auto-seeds proportionalRewardPot[newEpochId] from defaultBaseYieldPot if unset.
    bool public autoBaseYieldScheduleEnabled;

    /// @notice Governance caps (0 = disabled). Applied on `increaseBaseYieldPot`.
    uint256 public maxBaseYieldIncreasePerTx;
    uint256 public maxProportionalRewardPotPerEpoch;
    /// @notice Auto-forfeit push commitment after this many `BaseYieldUnderfunded` strikes (0 = disabled).
    uint256 public baseYieldUnderfundStrikeLimit;
    mapping(uint256 => uint256) public baseYieldUnderfundStrikes;

    event BaseYieldGovernanceCapsUpdated(uint256 maxIncreasePerTx, uint256 maxPotPerEpoch, uint256 underfundStrikeLimit);
    
    // T2/T5: Track if distribution has been completed for an epoch
    mapping(uint256 => bool) public distributionCompleted; // epochId => completed

    // ============ Phase 4b: pull-based proportional distribution ============
    // Parallel to the push path. The owner enables a per-epoch pot whose denominator
    // (total activated stake at the epoch's close) is frozen from the EpochController
    // accumulator; each vault then permissionlessly claims pot*stake/total in O(1),
    // replacing the O(V) distribution loop. Integer-division dust (< 1 wei per claimant)
    // accrues in the pool and is sweepable by the owner once claiming is settled.
    mapping(uint256 => bool) public pullDistributionEnabled;          // epochId => enabled
    mapping(uint256 => uint256) public pullRewardPot;                 // epochId => total pot
    mapping(uint256 => uint256) public pullTotalStake;                // epochId => frozen denominator
    mapping(uint256 => uint256) public pullClaimedTotal;             // epochId => sum of claimed shares
    mapping(uint256 => mapping(address => bool)) public pullClaimed; // epochId => vault => claimed
    
    event ProportionalDistributionEnabled(uint256 indexed epochId, uint256 totalPot);
    event ProportionalRewardDistributed(address indexed vault, uint256 indexed epochId, uint256 amount, uint256 vaultStake, uint256 totalStake);
    event PoolFunded(address indexed funder, uint256 amount);
    event RewardsReturnedToOwner(uint256 indexed epochId, uint256 amount, string reason);
    event AutoDistributionTriggered(uint256 indexed epochId); // T2: Emitted when auto-distribution is triggered
    event RiskEventPayoutTriggered(uint256 indexed epochId, uint256 amount);
    event RiskEventPayoutRecipientUpdated(address indexed newRecipient);
    event AutomaticRiskFundingExecuted(uint256 indexed riskEpochId, uint256 amount);
    event AutomaticRiskFundingSkipped(uint256 indexed riskEpochId, string reason);
    event PullDistributionEnabled(uint256 indexed epochId, uint256 totalPot, uint256 totalStake);
    event PullRewardClaimed(address indexed vault, uint256 indexed epochId, uint256 amount, uint256 vaultStake, uint256 totalStake);
    event BaseYieldPotIncreased(uint256 indexed epochId, uint256 delta, uint256 newTotal);
    event DefaultBaseYieldPotIncreased(uint256 delta, uint256 newTotal);
    event AutoBaseYieldScheduleUpdated(bool enabled);
    event AutoBaseYieldPotSeeded(uint256 indexed epochId, uint256 amount);
    event AutoBaseYieldSeedSkipped(uint256 indexed epochId, string reason);
    event BaseYieldUnderfunded(uint256 indexed epochId, uint256 pot, uint256 balance);
    event BaseYieldCommitmentForfeited(uint256 indexed epochId, uint256 forfeitedAmount);
    
    constructor(address _rewardToken, address _epochController) Ownable() {
        require(_rewardToken != address(0), "RewardsPool: invalid token");
        require(_epochController != address(0), "RewardsPool: invalid epoch controller");
        rewardToken = IERC20(_rewardToken);
        epochController = EpochController(_epochController);
    }
    
    // ============ R-01: Fund rewards pool ============
    function fund(uint256 amount) external {
        require(amount > 0, "RewardsPool: amount must be > 0");
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        emit PoolFunded(msg.sender, amount);
    }
    
    // ============ R-02: Monotonic base-yield pot scheduling ============
    function _requireBaseYieldPotEligible(uint256 epochId) internal view {
        uint256 currentEpochId = epochController.currentEpochId();
        require(
            epochId > currentEpochId || epochController.isEpochClosed(epochId),
            "RewardsPool: can only set future epochs or closed epochs"
        );
        require(!distributionCompleted[epochId], "RewardsPool: distribution already completed");
        require(!pullDistributionEnabled[epochId], "RewardsPool: pull distribution active");
    }

    function increaseBaseYieldPot(uint256 epochId, uint256 delta) public onlyOwner {
        require(delta > 0, "RewardsPool: delta must be > 0");
        _requireBaseYieldPotEligible(epochId);
        uint256 oldPot = proportionalRewardPot[epochId];
        uint256 newPot = oldPot + delta;
        if (maxBaseYieldIncreasePerTx > 0) {
            require(delta <= maxBaseYieldIncreasePerTx, "RewardsPool: increase exceeds per-tx cap");
        }
        if (maxProportionalRewardPotPerEpoch > 0) {
            require(newPot <= maxProportionalRewardPotPerEpoch, "RewardsPool: pot exceeds per-epoch cap");
        }
        proportionalDistributionEnabled[epochId] = true;
        proportionalRewardPot[epochId] = newPot;
        if (oldPot == 0) {
            emit ProportionalDistributionEnabled(epochId, newPot);
        }
        require(
            rewardToken.balanceOf(address(this)) >= newPot,
            "RewardsPool: fund-to-commit"
        );
        emit BaseYieldPotIncreased(epochId, delta, newPot);
    }

    function setBaseYieldGovernanceCaps(
        uint256 maxIncreasePerTx,
        uint256 maxPotPerEpoch,
        uint256 underfundStrikeLimit
    ) external onlyOwner {
        maxBaseYieldIncreasePerTx = maxIncreasePerTx;
        maxProportionalRewardPotPerEpoch = maxPotPerEpoch;
        baseYieldUnderfundStrikeLimit = underfundStrikeLimit;
        emit BaseYieldGovernanceCapsUpdated(maxIncreasePerTx, maxPotPerEpoch, underfundStrikeLimit);
    }

    function _forfeitBaseYieldCommitmentInternal(uint256 epochId) internal {
        if (!proportionalDistributionEnabled[epochId]) {
            return;
        }
        uint256 forfeited = proportionalRewardPot[epochId];
        proportionalRewardPot[epochId] = 0;
        proportionalDistributionEnabled[epochId] = false;
        emit BaseYieldCommitmentForfeited(epochId, forfeited);
    }

    /// @notice Ops forfeiture at stack retire — clears unfunded / unwanted push commitment (pull epochs unaffected).
    function forfeitBaseYieldCommitment(uint256 epochId) external onlyOwner {
        _requireBaseYieldPotEligible(epochId);
        require(proportionalDistributionEnabled[epochId], "RewardsPool: no commitment");
        _forfeitBaseYieldCommitmentInternal(epochId);
    }

    function increaseDefaultBaseYieldPot(uint256 delta) external onlyOwner {
        require(delta > 0, "RewardsPool: delta must be > 0");
        defaultBaseYieldPot += delta;
        emit DefaultBaseYieldPotIncreased(delta, defaultBaseYieldPot);
    }

    function setAutoBaseYieldScheduleEnabled(bool enabled) external onlyOwner {
        autoBaseYieldScheduleEnabled = enabled;
        emit AutoBaseYieldScheduleUpdated(enabled);
    }

    function fundAndIncreaseBaseYieldPot(uint256 epochId, uint256 amount) external onlyOwner {
        require(amount > 0, "RewardsPool: amount must be > 0");
        rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        emit PoolFunded(msg.sender, amount);
        increaseBaseYieldPot(epochId, amount);
    }

    function fundAndIncreaseBaseYieldPotBatch(uint256[] calldata epochIds, uint256[] calldata amounts) external onlyOwner {
        require(epochIds.length == amounts.length, "RewardsPool: length mismatch");
        uint256 total;
        for (uint256 i = 0; i < amounts.length; i++) {
            total += amounts[i];
        }
        require(total > 0, "RewardsPool: total must be > 0");
        rewardToken.safeTransferFrom(msg.sender, address(this), total);
        emit PoolFunded(msg.sender, total);
        for (uint256 i = 0; i < epochIds.length; i++) {
            if (amounts[i] > 0) {
                increaseBaseYieldPot(epochIds[i], amounts[i]);
            }
        }
    }

    /// @dev Deprecated absolute setter — use increaseBaseYieldPot / fundAndIncreaseBaseYieldPot.
    function setProportionalDistribution(uint256 /* epochId */, uint256 /* totalPot */) external pure {
        revert("RewardsPool: setProportionalDistribution deprecated; use increaseBaseYieldPot");
    }

    /**
     * @notice At global epoch start, auto-seed the current epoch's base-yield pot from defaultBaseYieldPot if unset.
     * @dev Only EpochController; call after checkAndAutoDistribute + tryAutoFundRiskPayoutForEpochStart.
     */
    function tryAutoSeedBaseYieldPotForEpochStart(uint256 newEpochId) external {
        require(msg.sender == address(epochController), "RewardsPool: only epoch controller");
        if (!autoBaseYieldScheduleEnabled) {
            emit AutoBaseYieldSeedSkipped(newEpochId, "disabled");
            return;
        }
        if (defaultBaseYieldPot == 0) {
            emit AutoBaseYieldSeedSkipped(newEpochId, "default zero");
            return;
        }
        if (proportionalDistributionEnabled[newEpochId]) {
            emit AutoBaseYieldSeedSkipped(newEpochId, "already scheduled");
            return;
        }
        proportionalDistributionEnabled[newEpochId] = true;
        proportionalRewardPot[newEpochId] = defaultBaseYieldPot;
        emit ProportionalDistributionEnabled(newEpochId, defaultBaseYieldPot);
        emit AutoBaseYieldPotSeeded(newEpochId, defaultBaseYieldPot);
    }

    function setRiskEventPayoutRecipient(address _recipient) external onlyOwner {
        require(_recipient != address(0), "RewardsPool: invalid recipient");
        riskEventPayoutRecipient = _recipient;
        emit RiskEventPayoutRecipientUpdated(_recipient);
    }

    function setAutomaticRiskFundingEnabled(bool enabled) external onlyOwner {
        automaticRiskFundingEnabled = enabled;
    }

    function setRiskAutoFundingBps(uint256 bps) external onlyOwner {
        require(bps <= 10_000, "RewardsPool: bps exceeds 100%");
        riskAutoFundingBps = bps;
    }

    function setRiskAutoFundingMinMax(uint256 minAmount, uint256 maxAmount) external onlyOwner {
        require(maxAmount == 0 || maxAmount >= minAmount, "RewardsPool: max lt min");
        riskAutoFundingMinAmount = minAmount;
        riskAutoFundingMaxAmount = maxAmount;
    }
    
    // ============ R-03: Distribute rewards proportionally to all registered vaults (internal) ============
    function _distributeProportionalRewards(uint256 epochId) internal {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        require(proportionalDistributionEnabled[epochId], "RewardsPool: proportional distribution not enabled");
        
        uint256 totalPot = proportionalRewardPot[epochId];
        require(totalPot > 0, "RewardsPool: total pot must be > 0");
        require(rewardToken.balanceOf(address(this)) >= totalPot, "RewardsPool: insufficient balance");

        // Prevent reentrancy-based double distribution.
        distributionCompleted[epochId] = true;

        // Get all registered vaults from EpochController
        address[] memory registeredVaults = epochController.getRegisteredVaults();
        require(registeredVaults.length > 0, "RewardsPool: no registered vaults");
        
        // Calculate total staked balance across all vaults
        uint256 totalStaked = 0;
        uint256[] memory vaultStakes = new uint256[](registeredVaults.length);
        
        for (uint256 i = 0; i < registeredVaults.length; i++) {
            if (epochController.isRegistered(registeredVaults[i])) {
                // T1/T6: Use the lower of snapshot stake and current stake for distribution
                // This prevents manipulation:
                // - If stake increases after epoch close (deposits), use snapshot (lower)
                // - If stake decreases after epoch close (withdrawals), use current stake (lower)
                uint256 snapshotStake = 0;
                uint256 currentStake = 0;
                
                // Try to get snapshot stake first
                (bool snapshotSuccess, bytes memory snapshotData) = registeredVaults[i].staticcall(
                    abi.encodeWithSignature("getEpochEndStake(uint256)", epochId)
                );
                
                if (snapshotSuccess && snapshotData.length == 32) {
                    snapshotStake = abi.decode(snapshotData, (uint256));
                }
                
                // Get current stake
                (bool currentSuccess, bytes memory currentData) = registeredVaults[i].staticcall(
                    abi.encodeWithSignature("getActivatedStake()")
                );
                if (currentSuccess && currentData.length == 32) {
                    currentStake = abi.decode(currentData, (uint256));
                }
                
                // Use the lower of snapshot and current stake
                uint256 vaultStake = 0;
                if (snapshotStake > 0 && currentStake > 0) {
                    vaultStake = snapshotStake < currentStake ? snapshotStake : currentStake;
                } else if (snapshotStake > 0) {
                    vaultStake = snapshotStake;
                } else if (currentStake > 0) {
                    vaultStake = currentStake; // T10: Fallback to current stake if snapshot doesn't exist
                }
                
                if (vaultStake > 0) {
                    vaultStakes[i] = vaultStake;
                    totalStaked += vaultStake;
                }
            }
        }
        
        // Edge case: If there are no stakers, return rewards to owner instead of reverting
        if (totalStaked == 0) {
            // Return the reward pot to the owner (who scheduled the distribution)
            address owner = owner();
            rewardToken.safeTransfer(owner, totalPot);
            
            // Clear the distribution state for this epoch
            proportionalDistributionEnabled[epochId] = false;
            proportionalRewardPot[epochId] = 0;
            
            // T2/T5: Mark as completed even though no distribution happened
            distributionCompleted[epochId] = true;
            
            emit RewardsReturnedToOwner(epochId, totalPot, "No stakers in epoch");
            return; // Exit early - no distribution needed
        }
        
        // Distribute proportionally to each vault
        uint256 distributedTotal = 0;
        for (uint256 i = 0; i < registeredVaults.length; i++) {
            if (epochController.isRegistered(registeredVaults[i]) && vaultStakes[i] > 0) {
                // Calculate proportional share: (vaultStake / totalStaked) * totalPot
                uint256 vaultShare = (totalPot * vaultStakes[i]) / totalStaked;
                
                if (vaultShare > 0) {
                    // Transfer tokens to vault
                    rewardToken.safeTransfer(registeredVaults[i], vaultShare);
                    
                    // VULN-033 FIX: Use try-catch to prevent DoS if one vault fails
                    // Don't revert entire distribution if a single vault's hook fails
                    (bool success, ) = registeredVaults[i].call(
                        abi.encodeWithSignature("onRewardsReceived(uint256,uint256)", epochId, vaultShare)
                    );
                    
                    if (success) {
                        emit ProportionalRewardDistributed(registeredVaults[i], epochId, vaultShare, vaultStakes[i], totalStaked);
                        distributedTotal += vaultShare;
                    } else {
                        // VULN-033 FIX: Emit event for failed vault but continue distribution
                        // Tokens were already transferred, so they're in the vault but hook failed
                        // This prevents a single malicious/buggy vault from DoS'ing all distributions
                        emit ProportionalRewardDistributed(registeredVaults[i], epochId, vaultShare, vaultStakes[i], totalStaked);
                        distributedTotal += vaultShare; // Still count as distributed (tokens were transferred)
                    }
                }
            }
        }
        
        // Handle rounding: if there's a remainder, add it to the largest vault
        if (distributedTotal < totalPot) {
            uint256 remainder = totalPot - distributedTotal;
            // Find vault with largest stake
            uint256 maxStakeIdx = 0;
            uint256 maxStake = 0;
            for (uint256 i = 0; i < registeredVaults.length; i++) {
                if (vaultStakes[i] > maxStake) {
                    maxStake = vaultStakes[i];
                    maxStakeIdx = i;
                }
            }
            
            if (remainder > 0 && maxStake > 0) {
                rewardToken.safeTransfer(registeredVaults[maxStakeIdx], remainder);
                // VULN-033 FIX: Use try-catch for remainder handling too
                (bool success, ) = registeredVaults[maxStakeIdx].call(
                    abi.encodeWithSignature("onRewardsReceived(uint256,uint256)", epochId, remainder)
                );
                // Don't revert if hook fails - tokens were already transferred
                if (success) {
                    distributedTotal += remainder;
                } else {
                    // Still count as distributed (tokens were transferred)
                    distributedTotal += remainder;
                }
            }
        }
        
        // distributionCompleted is set up front to prevent reentrancy
    }
    
    // ============ R-04: Trigger proportional distribution (can be called by anyone) ============
    function triggerProportionalDistribution(uint256 epochId) external {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        require(proportionalDistributionEnabled[epochId], "RewardsPool: proportional distribution not enabled");
        require(!distributionCompleted[epochId], "RewardsPool: distribution already completed");
        
        _distributeProportionalRewards(epochId);
    }
    
    // ============ T3: Trigger arbitrary distribution for any closed epoch ============
    /**
     * @notice T3: Trigger distribution for any closed epoch with a specified amount
     * @dev Allows triggering distribution even if not pre-set via setProportionalDistribution
     * @param epochId The closed epoch to distribute rewards for
     * @param totalPot The total reward amount to distribute
     */
    function triggerArbitraryDistribution(uint256 epochId, uint256 totalPot) external onlyOwner {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        require(!distributionCompleted[epochId], "RewardsPool: distribution already completed");
        require(!pullDistributionEnabled[epochId], "RewardsPool: pull distribution active");
        require(totalPot > 0, "RewardsPool: total pot must be > 0");
        require(rewardToken.balanceOf(address(this)) >= totalPot, "RewardsPool: insufficient balance");
        
        // Set distribution state if not already set
        if (!proportionalDistributionEnabled[epochId]) {
            proportionalDistributionEnabled[epochId] = true;
            proportionalRewardPot[epochId] = totalPot;
            emit ProportionalDistributionEnabled(epochId, totalPot);
        } else {
            // If already set, use the pre-set amount (or override if owner wants to change it)
            proportionalRewardPot[epochId] = totalPot;
        }
        
        // Distribute rewards
        _distributeProportionalRewards(epochId);
    }
    
    // ============ T3: Set arbitrary distribution for closed epoch (without triggering) ============
    /**
     * @notice T3: Set distribution for a closed epoch without triggering (for testing auto-distribution)
     * @dev Allows setting distribution for closed epochs so auto-distribution can trigger them
     * @param epochId The closed epoch to set distribution for
     * @param totalPot The total reward amount to distribute
     */
    function setArbitraryDistribution(uint256 epochId, uint256 totalPot) external onlyOwner {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        require(!distributionCompleted[epochId], "RewardsPool: distribution already completed");
        require(!pullDistributionEnabled[epochId], "RewardsPool: pull distribution active");
        require(totalPot > 0, "RewardsPool: total pot must be > 0");
        
        // Set distribution state
        proportionalDistributionEnabled[epochId] = true;
        proportionalRewardPot[epochId] = totalPot;
        emit ProportionalDistributionEnabled(epochId, totalPot);
        // Note: Don't trigger distribution - let auto-distribution handle it
    }
    
    // ============ T2: Check and auto-distribute pending distributions ============
    /**
     * @notice T2: Check if previous epoch has pending distribution and auto-trigger it
     * @dev Called by EpochController when starting a new epoch
     * @param previousEpochId The epoch that just closed (currentEpochId - 1)
     */
    function checkAndAutoDistribute(uint256 previousEpochId) external {
        // Only EpochController can call this
        require(msg.sender == address(epochController), "RewardsPool: only epoch controller");
        
        // Check if previous epoch is closed and has pending distribution
        if (previousEpochId == 0) {
            return; // Epoch 0 doesn't have a previous epoch
        }
        
        if (!epochController.isEpochClosed(previousEpochId)) {
            return; // Previous epoch not closed yet
        }
        
        if (!proportionalDistributionEnabled[previousEpochId]) {
            return; // No distribution set for previous epoch
        }
        
        if (distributionCompleted[previousEpochId]) {
            return; // Already distributed
        }
        
        // Check if we have enough balance
        uint256 totalPot = proportionalRewardPot[previousEpochId];
        uint256 bal = rewardToken.balanceOf(address(this));
        if (bal < totalPot) {
            emit BaseYieldUnderfunded(previousEpochId, totalPot, bal);
            uint256 strikes = ++baseYieldUnderfundStrikes[previousEpochId];
            if (baseYieldUnderfundStrikeLimit > 0 && strikes >= baseYieldUnderfundStrikeLimit) {
                _forfeitBaseYieldCommitmentInternal(previousEpochId);
            }
            return; // Not enough balance, skip auto-distribution
        }
        
        // Auto-trigger distribution (use try-catch to prevent blocking epoch start)
        // Note: We need to call an external function for try-catch to work
        try this.autoDistributeInternal(previousEpochId) {
            emit AutoDistributionTriggered(previousEpochId);
        } catch {
            // Don't revert - auto-distribution failure shouldn't block epoch start
            // Event will not be emitted, but that's okay
        }
    }
    
    // ============ Internal helper to expose _distributeProportionalRewards for try-catch ============
    /**
     * @dev External wrapper for internal function to allow try-catch in checkAndAutoDistribute
     * Only callable by this contract (for try-catch)
     */
    function autoDistributeInternal(uint256 epochId) external {
        require(msg.sender == address(this), "RewardsPool: internal only");
        _distributeProportionalRewards(epochId);
    }

    function _deliverRiskEventPayout(uint256 epochId, uint256 amount) internal {
        rewardToken.safeTransfer(riskEventPayoutRecipient, amount);
        (bool success, ) = riskEventPayoutRecipient.call(
            abi.encodeWithSignature("notifyRiskEventPayout(uint256,uint256)", epochId, amount)
        );
        require(success, "RewardsPool: payout notify failed");
        emit RiskEventPayoutTriggered(epochId, amount);
    }

    /**
     * @notice At global epoch start (newEpochId), optionally fund risk epoch (newEpochId - 2) once from pool balance bps.
     * @dev Only EpochController; call after checkAndAutoDistribute so balance reflects proportional payout in the same tx.
     */
    function tryAutoFundRiskPayoutForEpochStart(uint256 newEpochId) external {
        require(msg.sender == address(epochController), "RewardsPool: only epoch controller");
        if (!automaticRiskFundingEnabled) {
            return;
        }
        if (newEpochId < 3) {
            return;
        }
        uint256 riskEpochId = newEpochId - 2;
        if (automaticRiskFundingCompleted[riskEpochId]) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "already completed");
            return;
        }
        if (!epochController.isEpochClosed(riskEpochId)) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "risk epoch not closed");
            return;
        }
        if (riskEventPayoutRecipient == address(0)) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "no recipient");
            return;
        }
        if (riskAutoFundingBps == 0) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "bps zero");
            return;
        }

        uint256 bal = rewardToken.balanceOf(address(this));
        uint256 raw = (bal * riskAutoFundingBps) / 10_000;
        uint256 amount = raw;
        if (riskAutoFundingMaxAmount > 0 && amount > riskAutoFundingMaxAmount) {
            amount = riskAutoFundingMaxAmount;
        }
        if (riskAutoFundingMinAmount > 0 && amount < riskAutoFundingMinAmount) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "below min");
            return;
        }
        if (amount == 0) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "zero amount");
            return;
        }
        if (bal < amount) {
            emit AutomaticRiskFundingSkipped(riskEpochId, "insufficient balance");
            return;
        }

        _deliverRiskEventPayout(riskEpochId, amount);
        automaticRiskFundingCompleted[riskEpochId] = true;
        emit AutomaticRiskFundingExecuted(riskEpochId, amount);
    }

    /**
     * @notice Trigger a risk event payout for a closed epoch.
     * @dev Transfers funds to the risk payout recipient and notifies EpochManager. Does not set automaticRiskFundingCompleted.
     */
    function triggerRiskEventPayout(uint256 epochId, uint256 amount) external onlyOwner {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        require(amount > 0, "RewardsPool: amount must be > 0");
        require(riskEventPayoutRecipient != address(0), "RewardsPool: payout recipient not set");
        require(rewardToken.balanceOf(address(this)) >= amount, "RewardsPool: insufficient balance");

        _deliverRiskEventPayout(epochId, amount);
    }
    
    // ============ Phase 4b: pull-based proportional distribution ============

    /**
     * @notice Enable a pull-based proportional distribution for a closed epoch.
     * @dev Freezes the denominator from the EpochController's global activated-stake
     *      accumulator. Vaults then self-service claim via claimProportionalReward.
     * @param epochId The closed epoch to distribute rewards for.
     * @param totalPot The total reward amount to distribute (must be funded in this pool).
     */
    function enablePullDistribution(uint256 epochId, uint256 totalPot) external onlyOwner {
        require(epochController.isEpochClosed(epochId), "RewardsPool: epoch must be closed");
        // VULN-073/069: the settlement FSM is the real freeze barrier. Only freeze the
        // denominator once the epoch is Claimable (settlement window elapsed + finalized),
        // so late settlements cannot mature into an already-frozen denominator.
        require(
            epochController.epochPhase(epochId) == EpochController.EpochPhase.Claimable,
            "RewardsPool: epoch not claimable"
        );
        require(totalPot > 0, "RewardsPool: total pot must be > 0");
        require(!pullDistributionEnabled[epochId], "RewardsPool: pull already enabled");
        // VULN-074: push and pull legs are mutually exclusive per epoch so a pot cannot be
        // paid twice out of the commingled balance.
        require(
            !proportionalDistributionEnabled[epochId] && !distributionCompleted[epochId],
            "RewardsPool: push distribution active"
        );
        require(rewardToken.balanceOf(address(this)) >= totalPot, "RewardsPool: insufficient balance");

        uint256 totalStake = epochController.totalActivatedStakeAtEpochClose(epochId);
        require(totalStake > 0, "RewardsPool: no stake at epoch close");

        pullDistributionEnabled[epochId] = true;
        pullRewardPot[epochId] = totalPot;
        pullTotalStake[epochId] = totalStake;

        emit PullDistributionEnabled(epochId, totalPot, totalStake);
    }

    /**
     * @notice Permissionlessly claim a vault's proportional reward for a closed epoch.
     * @dev share = pot * stakeAtClose_v / totalStakeAtClose. Idempotent per vault.
     * @param epochId The epoch whose pull distribution was enabled.
     * @param vault The vault to claim for (anyone may trigger the claim).
     * @return share The amount transferred to the vault.
     */
    function claimProportionalReward(uint256 epochId, address vault) external nonReentrant returns (uint256 share) {
        require(pullDistributionEnabled[epochId], "RewardsPool: pull not enabled");
        // VULN-073/069: claims only against a fully-settled (Claimable) epoch.
        require(
            epochController.epochPhase(epochId) == EpochController.EpochPhase.Claimable,
            "RewardsPool: epoch not claimable"
        );
        // VULN-068: the numerator is read from `vault`; only registered vaults may claim
        // so an attacker cannot pass a fake contract reporting an inflated getEpochEndStake.
        require(epochController.isRegistered(vault), "RewardsPool: vault not registered");
        // VULN-075: the vault's stake must be part of the global accumulator (the
        // denominator); a registered-but-non-reporting vault would otherwise draw a share
        // against a denominator that never counted it.
        require(IPullRewardVault(vault).reportsToAccumulator(), "RewardsPool: vault not in accumulator");
        // VULN-085: only the vault or its owner may trigger the claim, removing third-party
        // timing grief while keeping self-service.
        require(
            msg.sender == vault || msg.sender == Ownable(vault).owner(),
            "RewardsPool: not vault or owner"
        );
        require(!pullClaimed[epochId][vault], "RewardsPool: already claimed");

        uint256 totalStake = pullTotalStake[epochId];
        require(totalStake > 0, "RewardsPool: no stake at epoch close");

        uint256 vaultStake = IPullRewardVault(vault).getEpochEndStake(epochId);
        require(vaultStake > 0, "RewardsPool: vault has no stake at close");

        share = (pullRewardPot[epochId] * vaultStake) / totalStake;
        // VULN-071: cap cumulative claims to the funded pot, not the commingled balance,
        // so an inflated numerator cannot draw from other epochs' pots.
        require(pullClaimedTotal[epochId] + share <= pullRewardPot[epochId], "RewardsPool: exceeds pot");

        // Mark claimed before external interactions (reentrancy guard).
        pullClaimed[epochId][vault] = true;
        pullClaimedTotal[epochId] += share;

        if (share > 0) {
            rewardToken.safeTransfer(vault, share);
            // Mirror the push path: don't let a buggy vault hook block the claim.
            (bool ok, ) = vault.call(
                abi.encodeWithSignature("onRewardsReceived(uint256,uint256)", epochId, share)
            );
            ok; // tokens already transferred; hook result is advisory
        }

        emit PullRewardClaimed(vault, epochId, share, vaultStake, totalStake);
    }

    // Dust policy (4b): integer-division remainder (pot - Σ floor(pot*stake_v/total),
    // strictly < 1 wei per eligible vault) is intentionally left in the pool. It cannot be
    // swept eagerly without an O(V) pass over eligible vaults (which the pull model removes),
    // so it simply accrues and is absorbed into a future distribution's funded balance.

    // ============ View functions ============
    function balance() external view returns (uint256) {
        return rewardToken.balanceOf(address(this));
    }
    
    function getProportionalRewardPot(uint256 epochId) external view returns (uint256) {
        return proportionalRewardPot[epochId];
    }

    /**
     * @notice Sleeve-aware epoch-end stake for external weight modules (vote recusal, etc.).
     * @dev Calls vault.getEpochEndStake with msg.sender = this pool so poolToSleeve routing applies.
     */
    function viewVaultEpochEndStake(address vault, uint256 epochId) external view returns (uint256) {
        return IPullRewardVault(vault).getEpochEndStake(epochId);
    }
}

