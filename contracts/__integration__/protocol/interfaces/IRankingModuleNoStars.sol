// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IRankingModuleNoStars
 * @notice Ranking module with 10-bit risk percentage slots only (no score/stars); smaller calldata/storage than IRankingModule.
 */
interface IRankingModuleNoStars {
    function onEpochStart(uint256 epochId) external;
    function getStagedSubmissionEpoch(address user) external view returns (uint256);
    function getProjectIndex(uint256 epochId, bytes32 projectId) external view returns (uint256);
    function getVaultSubmission(uint256 epochId, address vaultAddress) external view returns (uint256[] memory);
    function epochProjectCount(uint256 epochId) external view returns (uint256);
    function getVaultRiskVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex
    ) external view returns (uint256 riskPct, bool submitted);
}
