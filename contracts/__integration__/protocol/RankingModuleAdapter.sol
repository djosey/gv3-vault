// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IRankingModule.sol";
import "./interfaces/IRankingEpochHook.sol";

/**
 * @title RankingModuleAdapter
 * @notice Thin forwarder to an underlying IRankingModule (typically RankingSubmission).
 * @dev Lets you point EpochController and EpochManager at a stable adapter address while migrating
 *      or wrapping a legacy module. The underlying RankingSubmission must authorize this adapter
 *      via setEpochSyncDelegate so onEpochStart can be forwarded (msg.sender is this contract).
 */
contract RankingModuleAdapter is IRankingModule, IRankingEpochHook {
    IRankingModule public immutable underlying;

    constructor(address _underlying) {
        require(_underlying != address(0), "RankingModuleAdapter: invalid underlying");
        underlying = IRankingModule(_underlying);
    }

    function onEpochStart(uint256 epochId) external override(IRankingEpochHook, IRankingModule) {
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
    ) external view returns (uint256 riskPct, uint256 stars, bool submitted) {
        return underlying.getVaultRiskVote(epochId, vaultAddress, projectIndex);
    }
}
