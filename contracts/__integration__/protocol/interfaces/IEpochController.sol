// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @notice Minimal epoch-controller surface consumed by Vault, VaultLogic, and VaultFactory.
 * @dev Protocol implementation: EpochController.sol
 */
interface IEpochController {
    function currentEpochId() external view returns (uint256);

    function owner() external view returns (address);

    function isEpochActive(uint256 epochId) external view returns (bool);

    function isEpochClosed(uint256 epochId) external view returns (bool);

    function isRegistered(address vault) external view returns (bool);

    function vaultRegistrationEpoch(address vault) external view returns (uint256);

    function lastFinalizedEpoch() external view returns (uint256);

    function rankingSubmission() external view returns (address);

    function registerVault(address vault) external;

    function deregisterVault(address vault) external;

    function registerPendingActivation(uint256 activationEpoch) external;

    function clearPendingActivation() external;

    function recordVaultActivatedStakeDelta(
        uint256 effectiveEpoch,
        uint256 oldStake,
        uint256 newStake
    ) external;

    function epochEndTime(uint256 epochId) external view returns (uint256);

    function epochClosedAt(uint256 epochId) external view returns (uint256);

    function getEpochIdAtTimestamp(uint256 timestamp) external view returns (uint256);
}
