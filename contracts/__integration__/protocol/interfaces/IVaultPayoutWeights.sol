// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IVaultPayoutWeights
 * @notice Pluggable vault-level weights for risk payout distribution.
 * @dev Implementations read context via the provided EpochManager address.
 */
interface IVaultPayoutWeights {
    function getEventWeightTotal(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256);

    function getVaultVoteWeight(address epochManager, uint256 epochId, uint256 reportId, address vault)
        external
        view
        returns (uint256 voteWeight);
}
