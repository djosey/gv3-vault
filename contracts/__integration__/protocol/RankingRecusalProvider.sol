// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IVoteWeightProvider.sol";
import "./interfaces/IRankingModuleNoStars.sol";

interface IRewardsPoolEpochStakeView {
    function viewVaultEpochEndStake(address vault, uint256 epochId) external view returns (uint256);
}

/**
 * @title RankingRecusalProvider
 * @notice W_v = S_v * (10000 - f_bps) / 10000 where f_bps = sum of ranking riskPct over implicated projects.
 */
contract RankingRecusalProvider is IVoteWeightProvider {
    uint256 private constant BPS = 10_000;

    address public immutable rankingSubmission;
    address public immutable rewardsPool;

    constructor(address _rankingSubmission, address _rewardsPool) {
        require(_rankingSubmission != address(0), "RankingRecusalProvider: zero ranking");
        require(_rewardsPool != address(0), "RankingRecusalProvider: zero pool");
        rankingSubmission = _rankingSubmission;
        rewardsPool = _rewardsPool;
    }

    function getVoteWeight(
        uint256 epochId,
        address vault,
        uint256[] calldata projectIndices
    ) external view override returns (uint256 weight, uint16 fBps) {
        fBps = _recusalBps(epochId, vault, projectIndices);
        uint256 stake = IRewardsPoolEpochStakeView(rewardsPool).viewVaultEpochEndStake(vault, epochId);
        if (stake == 0 || fBps >= BPS) {
            return (0, fBps);
        }
        weight = (stake * (BPS - fBps)) / BPS;
    }

    function recusalBps(
        uint256 epochId,
        address vault,
        uint256[] calldata projectIndices
    ) external view returns (uint16) {
        return _recusalBps(epochId, vault, projectIndices);
    }

    function _recusalBps(
        uint256 epochId,
        address vault,
        uint256[] calldata projectIndices
    ) internal view returns (uint16) {
        uint256 totalPct = 0;
        for (uint256 i = 0; i < projectIndices.length; i++) {
            (uint256 riskPct, bool submitted) = IRankingModuleNoStars(rankingSubmission).getVaultRiskVote(
                epochId,
                vault,
                projectIndices[i]
            );
            if (submitted && riskPct > 0) {
                totalPct += riskPct;
            }
        }
        if (totalPct > 100) {
            totalPct = 100;
        }
        return uint16(totalPct * 100);
    }
}
