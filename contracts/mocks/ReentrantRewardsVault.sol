// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IRewardsPool {
    function triggerProportionalDistribution(uint256 epochId) external;
}

/**
 * @title ReentrantRewardsVault
 * @notice Test-only contract that reenters rewards distribution once.
 */
contract ReentrantRewardsVault {
    address public rewardsPool;
    bool public reentered;
    uint256 public stake;

    function setRewardsPool(address _rewardsPool) external {
        rewardsPool = _rewardsPool;
    }

    function setStake(uint256 _stake) external {
        stake = _stake;
    }

    function getActivatedStake() external view returns (uint256) {
        return stake;
    }

    function getEpochEndStake(uint256) external view returns (uint256) {
        return stake;
    }

    function onRewardsReceived(uint256 epochId, uint256) external {
        if (!reentered) {
            reentered = true;
            IRewardsPool(rewardsPool).triggerProportionalDistribution(epochId);
        }
    }
}
