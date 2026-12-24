// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IRankingModuleNoStars.sol";
import "./interfaces/IRankingEpochHook.sol";

/**
 * @title RankingModuleNoStarsAdapter
 * @notice Thin forwarder to an underlying IRankingModuleNoStars (typically CompactRankingSubmission).
 */
contract RankingModuleNoStarsAdapter is IRankingModuleNoStars, IRankingEpochHook {
    IRankingModuleNoStars public immutable underlying;

    constructor(address _underlying) {
        require(_underlying != address(0), "RankingModuleNoStarsAdapter: invalid underlying");
        underlying = IRankingModuleNoStars(_underlying);
    }

    function onEpochStart(uint256 epochId) external override(IRankingEpochHook, IRankingModuleNoStars) {
        underlying.onEpochStart(epochId);
    }

    function getStagedSubmissionEpoch(address user) external view returns (uint256) {
        return underlying.getStagedSubmissionEpoch(user);
    }

    function getProjectIndex(uint256 epochId, bytes32 projectId) external view returns (uint256) {
        return underlying.getProjectIndex(epochId, projectId);
    }

    function getVaultSubmission(uint256 epochId, address vaultAddress) external view returns (uint256[] memory) {
        return underlying.getVaultSubmission(epochId, vaultAddress);
    }

    function epochProjectCount(uint256 epochId) external view returns (uint256) {
        return underlying.epochProjectCount(epochId);
    }

    function getVaultRiskVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex
    ) external view returns (uint256 riskPct, bool submitted) {
        return underlying.getVaultRiskVote(epochId, vaultAddress, projectIndex);
    }
}
