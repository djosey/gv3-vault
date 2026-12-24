// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IPayoutPolicy.sol";

interface IEpochManagerShareFactor {
    function getEventWeightTotal(uint256 epochId, uint256 reportId) external view returns (uint256);
    function riskEventManager() external view returns (address);
}

interface IRiskEventManagerLegacyCostUsd {
    function getEpochEventCounts(uint256 epochId) external view returns (uint256 total, uint256 resolved, uint256 accepted);
    function getEpochEventIds(uint256 epochId) external view returns (uint256[] memory);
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

contract LegacyCostUsdPayoutPolicy is IPayoutPolicy {
    uint256 private constant FULL_RELEASE_BPS = 10_000;

    function policyId() external pure returns (string memory) {
        return "cost-usd";
    }

    function getEventShareFactor(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256) {
        IEpochManagerShareFactor manager = IEpochManagerShareFactor(epochManager);
        IRiskEventManagerLegacyCostUsd rem = IRiskEventManagerLegacyCostUsd(manager.riskEventManager());

        (uint256 total, uint256 resolved, uint256 accepted) = rem.getEpochEventCounts(epochId);
        if (total == 0 || resolved < total || accepted == 0) {
            return 0;
        }

        (, , , , bool isResolved, bool isAccepted, uint256 costUsd) = rem.getEvent(reportId);
        if (!isResolved || !isAccepted || costUsd == 0) {
            return 0;
        }

        uint256 eventValue = this.getNormalizedEventValue(epochManager, epochId, reportId);
        uint256 eventWeightTotal = manager.getEventWeightTotal(epochId, reportId);
        return eventValue * eventWeightTotal;
    }

    function getNormalizedEventValue(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256) {
        IRiskEventManagerLegacyCostUsd rem =
            IRiskEventManagerLegacyCostUsd(IEpochManagerShareFactor(epochManager).riskEventManager());
        uint256[] memory eventIds = rem.getEpochEventIds(epochId);
        if (eventIds.length == 1 && eventIds[0] == reportId) {
            return 1000;
        }

        uint256 totalCost = 0;
        uint256 targetCost = 0;
        for (uint256 i = 0; i < eventIds.length; i++) {
            (, , , , bool isResolved, bool isAccepted, uint256 costUsd) = rem.getEvent(eventIds[i]);
            if (!isResolved || !isAccepted || costUsd == 0) {
                continue;
            }

            totalCost += costUsd;
            if (eventIds[i] == reportId) {
                targetCost = costUsd;
            }
        }

        if (totalCost == 0 || targetCost == 0) {
            return 0;
        }

        return (1000 * targetCost) / totalCost;
    }

    function getReleaseScalarBps(address, uint256 originEpochId, uint256 payoutEpochId, uint256) external pure returns (uint256) {
        // Single-epoch release: distributeVaultShares calls with payoutEpochId == payout epoch (same as origin
        // for that pass). finalizeEpoch asks for the *next* epoch tranche (payoutEpochId == origin+1, ...);
        // tokens were already sent in distribute — do not roll a phantom balance into epochRiskPool[next].
        if (payoutEpochId != originEpochId) {
            return 0;
        }
        return FULL_RELEASE_BPS;
    }

    function getEventWeightTotal(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256) {
        return IEpochManagerShareFactor(epochManager).getEventWeightTotal(epochId, reportId);
    }
}
