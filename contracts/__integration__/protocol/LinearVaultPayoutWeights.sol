// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IRankingModuleNoStars.sol";
import "./interfaces/IVaultPayoutWeights.sol";

interface IRiskEventManagerForProjectIndex {
    function getEvent(uint256 reportId) external view returns (
        uint256 epochId,
        uint256 projectId,
        address reporter,
        address vault,
        bool resolved,
        bool accepted,
        uint256 costUsd
    );
}

interface IEpochManagerVaultWeightContext {
    function rankingSubmission() external view returns (address);
    function riskEventManager() external view returns (address);
    function getPayoutVaults() external view returns (address[] memory);
}

/**
 * @title LinearVaultPayoutWeights
 * @notice stake × riskPct per vault (no stars). Pair with IRankingModuleNoStars / CompactRankingSubmission.
 */
contract LinearVaultPayoutWeights is IVaultPayoutWeights {
    function getEventWeightTotal(address epochManager, uint256 epochId, uint256 reportId)
        external
        view
        override
        returns (uint256 total)
    {
        IEpochManagerVaultWeightContext em = IEpochManagerVaultWeightContext(epochManager);
        address rm = em.rankingSubmission();
        if (rm == address(0)) {
            return 0;
        }
        address rem = em.riskEventManager();
        if (rem == address(0)) {
            return 0;
        }
        uint256 projectIndex = _eventProjectIndex(rem, reportId);
        address[] memory vaults = em.getPayoutVaults();
        for (uint256 i = 0; i < vaults.length; i++) {
            total += _vaultWeight(rm, epochId, projectIndex, vaults[i]);
        }
    }

    function getVaultVoteWeight(address epochManager, uint256 epochId, uint256 reportId, address vault)
        external
        view
        override
        returns (uint256)
    {
        IEpochManagerVaultWeightContext em = IEpochManagerVaultWeightContext(epochManager);
        address rm = em.rankingSubmission();
        if (rm == address(0)) {
            return 0;
        }
        address rem = em.riskEventManager();
        if (rem == address(0)) {
            return 0;
        }
        uint256 projectIndex = _eventProjectIndex(rem, reportId);
        return _vaultWeight(rm, epochId, projectIndex, vault);
    }

    function _eventProjectIndex(address rem, uint256 reportId) internal view returns (uint256) {
        (, uint256 projectId, , , , ,) = IRiskEventManagerForProjectIndex(rem).getEvent(reportId);
        return projectId;
    }

    function _vaultWeight(address rm, uint256 epochId, uint256 projectIndex, address vault) internal view returns (uint256) {
        (uint256 riskPct, bool submitted) = IRankingModuleNoStars(rm).getVaultRiskVote(epochId, vault, projectIndex);
        if (!submitted || riskPct == 0) {
            return 0;
        }
        uint256 stake = _getVaultStake(vault, epochId);
        if (stake == 0) {
            return 0;
        }
        return stake * riskPct;
    }

    function _getVaultStake(address vault, uint256 epochId) internal view returns (uint256) {
        (bool success, bytes memory data) = vault.staticcall(abi.encodeWithSignature("getEpochEndStake(uint256)", epochId));
        if (success && data.length == 32) {
            return abi.decode(data, (uint256));
        }
        return 0;
    }
}
