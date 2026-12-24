// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IVaultWiring
 * @notice Hook surface for pluggable stake programs wired to a vault hub.
 * @dev Vault calls these on exclusive stake moves; GV3 epoch sync stays in Vault for the default wiring.
 */
interface IVaultWiring {
    function wiringId() external view returns (bytes32);

    function onStakeJoined(address vault, uint256 amount, uint256 effectiveEpoch) external;

    function onStakeLeft(address vault, uint256 amount, uint256 effectiveEpoch) external;

    function onRewardsReceived(address vault, uint256 epochId, uint256 amount) external;
}
