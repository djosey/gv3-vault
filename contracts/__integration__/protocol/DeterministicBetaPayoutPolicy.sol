// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IPayoutPolicy.sol";

interface IEpochManagerDeterministicWeights {
    function getEventWeightTotal(uint256 epochId, uint256 reportId) external view returns (uint256);
    function riskEventManager() external view returns (address);
    function epochController() external view returns (address);
}

interface IRiskEventManagerEventVault {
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

interface IEpochControllerOracleQualification {
    struct OracleCheckpoint {
        address vaultAddress;
        bytes32 projectKey;
        bytes32 inputsRoot;
        bytes32 transitionsRoot;
        bytes32 snapshotId;
        uint256 newlyActiveVulnerabilitiesCount;
        uint256 submittedAt;
    }

    function hasOracleCheckpoint(uint256 epochId, address vaultAddress) external view returns (bool);
    function getOracleCheckpoint(uint256 epochId, address vaultAddress) external view returns (OracleCheckpoint memory);
}

contract DeterministicBetaPayoutPolicy is IPayoutPolicy {
    uint256 private constant RELEASE_SCALAR_BPS = 2500;
    uint256 private constant RELEASE_EPOCH_SPAN = 4;

    function policyId() external pure returns (string memory) {
        return "deterministic-beta";
    }

    function getEventShareFactor(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256) {
        IEpochManagerDeterministicWeights manager = IEpochManagerDeterministicWeights(epochManager);
        (, , , address vaultAddress, , , ) = IRiskEventManagerEventVault(manager.riskEventManager()).getEvent(reportId);
        if (!_qualifiesForPayout(manager.epochController(), epochId, vaultAddress)) {
            return 0;
        }

        return manager.getEventWeightTotal(epochId, reportId);
    }

    function getNormalizedEventValue(address, uint256, uint256) external pure returns (uint256) {
        return 0;
    }

    function getReleaseScalarBps(address, uint256 originEpochId, uint256 payoutEpochId, uint256) external pure returns (uint256) {
        return _getReleaseScalarBps(originEpochId, payoutEpochId);
    }

    function getReleaseScalarBps(uint256 originEpochId, uint256 payoutEpochId) external pure returns (uint256) {
        return _getReleaseScalarBps(originEpochId, payoutEpochId);
    }

    function _getReleaseScalarBps(uint256 originEpochId, uint256 payoutEpochId) internal pure returns (uint256) {
        if (payoutEpochId < originEpochId) {
            return 0;
        }

        if (payoutEpochId >= originEpochId + RELEASE_EPOCH_SPAN) {
            return 0;
        }

        return RELEASE_SCALAR_BPS;
    }

    function qualifiesForPayout(address epochController, uint256 epochId, address vaultAddress) external view returns (bool) {
        return _qualifiesForPayout(epochController, epochId, vaultAddress);
    }

    function _qualifiesForPayout(address epochController, uint256 epochId, address vaultAddress) internal view returns (bool) {
        IEpochControllerOracleQualification controller = IEpochControllerOracleQualification(epochController);
        if (!controller.hasOracleCheckpoint(epochId, vaultAddress)) {
            return false;
        }

        IEpochControllerOracleQualification.OracleCheckpoint memory checkpoint = controller.getOracleCheckpoint(epochId, vaultAddress);
        return checkpoint.newlyActiveVulnerabilitiesCount > 0;
    }
}
