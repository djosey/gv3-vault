// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPayoutPolicy {
    function policyId() external view returns (string memory);
    function getEventShareFactor(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256);
    function getNormalizedEventValue(address epochManager, uint256 epochId, uint256 reportId) external view returns (uint256);
    function getReleaseScalarBps(
        address epochManager,
        uint256 originEpochId,
        uint256 payoutEpochId,
        uint256 reportId
    ) external view returns (uint256);
}
