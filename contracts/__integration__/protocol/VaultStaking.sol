// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "./EpochController.sol";

/**
 * @title VaultStaking
 * @notice Handles user stakes for a specific project with weighted risk scores.
 * @dev Implements O(1) reward distribution and score promotion logic.
 */
contract VaultStaking is ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable asset;
    EpochController public immutable epochController;
    address public immutable epochManager;
    string public projectName;

    uint256 public constant SCALE = 1e18;
    uint256[5] public multipliers = [10000, 5000, 2500, 1250, 1000]; // Scaled by 1000

    uint256 public weightedTotalStake;
    uint256 public rewardIndex;
    uint256 public pendingRewards;

    mapping(uint256 => uint256) public epochEndStakes;

    struct UserInfo {
        uint256 balance;
        uint256 weightedBalance;
        uint256 rewardIndex;
        uint256 claimableRewards;
        uint8 currentEpochScore;
        uint8 queuedNextScore;
        uint256 lastInteractionEpoch;
    }

    mapping(address => UserInfo) public userInfo;

    event Staked(address indexed user, uint256 amount, uint8 score);
    event Withdrawn(address indexed user, uint256 amount);
    event ScoreUpdated(address indexed user, uint8 newScore);
    event RewardsClaimed(address indexed user, uint256 amount);
    event PayoutReceived(uint256 amount, uint256 newRewardIndex);
    event PendingRewardsApplied(uint256 amount, uint256 newRewardIndex);

    constructor(address _epochManager, address _epochController, address _asset, string memory _projectName) {
        epochManager = _epochManager;
        epochController = EpochController(_epochController);
        asset = IERC20(_asset);
        projectName = _projectName;
    }

    modifier onlyEpochManager() {
        require(msg.sender == epochManager, "VaultStaking: only epoch manager");
        _;
    }

    /**
     * @notice Promote a user's queued score if a new epoch has started.
     */
    function _promoteScore(address user) internal {
        UserInfo storage u = userInfo[user];
        uint256 currentEpoch = epochController.currentEpochId();
        
        if (currentEpoch > u.lastInteractionEpoch) {
            // If the user had a balance, we need to update the global weighted total
            if (u.balance > 0) {
                weightedTotalStake -= u.weightedBalance;
                u.currentEpochScore = u.queuedNextScore;
                u.weightedBalance = (u.balance * multipliers[u.currentEpochScore]) / 1000;
                weightedTotalStake += u.weightedBalance;
            } else {
                u.currentEpochScore = u.queuedNextScore;
            }
            u.lastInteractionEpoch = currentEpoch;
        }
    }

    /**
     * @notice Update claimable rewards for a user based on the global reward index.
     */
    function _updateRewards(address user) internal {
        UserInfo storage u = userInfo[user];
        if (u.weightedBalance > 0) {
            uint256 diff = rewardIndex - u.rewardIndex;
            if (diff > 0) {
                u.claimableRewards += (u.weightedBalance * diff) / SCALE;
            }
        }
        u.rewardIndex = rewardIndex;
    }

    function _ensureEpochManagerAllowance(uint256 amount) internal {
        uint256 current = asset.allowance(address(this), epochManager);
        if (current < amount) {
            asset.safeIncreaseAllowance(epochManager, amount - current);
        }
    }

    function _applyPendingRewards() internal {
        if (pendingRewards > 0 && weightedTotalStake > 0) {
            uint256 amount = pendingRewards;
            pendingRewards = 0;
            rewardIndex += (amount * SCALE) / weightedTotalStake;
            emit PendingRewardsApplied(amount, rewardIndex);
        }
    }

    /**
     * @notice Stake tokens into the vault with a specific brokenness score.
     * @param amount Amount of tokens to stake.
     * @param score Brokenness score (0-4).
     */
    function stake(uint256 amount, uint8 score) external nonReentrant {
        require(score <= 4, "VaultStaking: invalid score");
        
        _promoteScore(msg.sender);
        _updateRewards(msg.sender);
        
        UserInfo storage u = userInfo[msg.sender];
        
        // Policy A: Score is locked while stake is non-zero
        if (u.balance > 0) {
            require(score == u.currentEpochScore, "VaultStaking: score locked for current epoch");
        } else {
            u.currentEpochScore = score;
            u.queuedNextScore = score;
            u.lastInteractionEpoch = epochController.currentEpochId();
        }

        if (amount > 0) {
            asset.safeTransferFrom(msg.sender, address(this), amount);
            
            uint256 weightedAmount = (amount * multipliers[u.currentEpochScore]) / 1000;
            
            u.balance += amount;
            u.weightedBalance += weightedAmount;
            weightedTotalStake += weightedAmount;
        }

        _applyPendingRewards();

        emit Staked(msg.sender, amount, u.currentEpochScore);
    }

    /**
     * @notice Set the score for the NEXT epoch.
     */
    function setNextScore(uint8 score) external {
        require(score <= 4, "VaultStaking: invalid score");
        UserInfo storage u = userInfo[msg.sender];
        u.queuedNextScore = score;
        emit ScoreUpdated(msg.sender, score);
    }

    /**
     * @notice Withdraw tokens from the vault.
     */
    function withdraw(uint256 amount) external nonReentrant {
        UserInfo storage u = userInfo[msg.sender];
        require(u.balance >= amount, "VaultStaking: insufficient balance");
        
        _promoteScore(msg.sender);
        _updateRewards(msg.sender);
        
        uint256 weightedAmount = (amount * multipliers[u.currentEpochScore]) / 1000;
        
        u.balance -= amount;
        u.weightedBalance -= weightedAmount;
        weightedTotalStake -= weightedAmount;

        _applyPendingRewards();
        
        asset.safeTransfer(msg.sender, amount);
        
        emit Withdrawn(msg.sender, amount);
    }

    /**
     * @notice Receive a security budget payout from the EpochManager.
     */
    function receivePayout(uint256 amount) external onlyEpochManager {
        _ensureEpochManagerAllowance(amount);
        if (weightedTotalStake > 0) {
            rewardIndex += (amount * SCALE) / weightedTotalStake;
            emit PayoutReceived(amount, rewardIndex);
        } else {
            pendingRewards += amount;
        }
    }

    /**
     * @notice Claim accumulated rewards.
     */
    function claimRewards() external nonReentrant {
        _promoteScore(msg.sender);
        _applyPendingRewards();
        _updateRewards(msg.sender);
        
        UserInfo storage u = userInfo[msg.sender];
        uint256 rewardAmount = u.claimableRewards;
        require(rewardAmount > 0, "VaultStaking: no rewards to claim");
        
        u.claimableRewards = 0;
        // The rewards are held by the EpochManager or this contract?
        // Spec says "Default reward token will be an ERC20 held by EpochManager".
        // So we should ask EpochManager to pay the user.
        (bool success, ) = epochManager.call(
            abi.encodeWithSignature("payReward(address,uint256)", msg.sender, rewardAmount)
        );
        require(success, "VaultStaking: reward payout failed");
        
        emit RewardsClaimed(msg.sender, rewardAmount);
    }
    
    /**
     * @notice Return the claimable rewards for a user, including pending ones.
     */
    function getClaimableRewards(address user) public view returns (uint256) {
        UserInfo storage u = userInfo[user];
        uint256 currentClaimable = u.claimableRewards;
        if (u.weightedBalance > 0) {
            uint256 diff = rewardIndex - u.rewardIndex;
            if (diff > 0) {
                currentClaimable += (u.weightedBalance * diff) / SCALE;
            }
        }
        return currentClaimable;
    }

    // View functions
    function userScores(address user) external view returns (uint8) {
        return userInfo[user].currentEpochScore;
    }
    
    function queuedScores(address user) external view returns (uint8) {
        return userInfo[user].queuedNextScore;
    }

    /**
     * @notice Return the total stake at the end of an epoch.
     */
    function getEpochEndStake(uint256 epochId) external view returns (uint256) {
        uint256 snapshot = epochEndStakes[epochId];
        if (snapshot > 0) {
            return snapshot;
        }
        // For active epochs, fall back to current stake to allow budget allocation.
        if (epochController.currentEpochId() == epochId && epochController.isEpochActive(epochId)) {
            return asset.balanceOf(address(this));
        }
        return 0;
    }

    /**
     * @notice Snapshot stake at epoch close.
     */
    function onEpochClose(uint256 epochId) external {
        require(msg.sender == address(epochController), "VaultStaking: only epoch controller");
        epochEndStakes[epochId] = asset.balanceOf(address(this));
    }
}
