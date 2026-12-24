// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IRankingModule.sol";

contract MockRankingModule is IRankingModule {
    uint256 public projectCount;
    mapping(uint256 => mapping(address => Vote)) internal votes;
    mapping(bytes32 => uint256) internal projectIndexByKey;

    struct Vote {
        uint256 riskPct;
        uint256 stars;
        bool submitted;
    }

    function setProjectCount(uint256 count) external {
        projectCount = count;
    }

    function setProjectIndex(bytes32 projectKey, uint256 index) external {
        projectIndexByKey[projectKey] = index + 1;
    }

    function setVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex,
        uint256 riskPct,
        uint256 stars,
        bool submitted
    ) external {
        votes[_voteKey(epochId, vaultAddress, projectIndex)][vaultAddress] = Vote({
            riskPct: riskPct,
            stars: stars,
            submitted: submitted
        });
    }

    function onEpochStart(uint256) external pure {}

    function getStagedSubmissionEpoch(address) external pure returns (uint256) {
        return 0;
    }

    function getProjectIndex(uint256, bytes32 projectId) external view returns (uint256) {
        uint256 indexPlusOne = projectIndexByKey[projectId];
        require(indexPlusOne > 0, "MockRankingModule: project not found");
        return indexPlusOne - 1;
    }

    function getVaultSubmission(uint256, address) external pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function epochProjectCount(uint256) external view returns (uint256) {
        return projectCount;
    }

    function getVaultRiskVote(
        uint256 epochId,
        address vaultAddress,
        uint256 projectIndex
    ) external view returns (uint256 riskPct, uint256 stars, bool submitted) {
        Vote memory vote = votes[_voteKey(epochId, vaultAddress, projectIndex)][vaultAddress];
        return (vote.riskPct, vote.stars, vote.submitted);
    }

    function _voteKey(uint256 epochId, address vaultAddress, uint256 projectIndex) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(epochId, vaultAddress, projectIndex)));
    }
}
