// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IVaultWiring.sol";

/**
 * @title UniverseStackWiring
 * @notice Marker wiring adapter for a universe sleeve (npm, go, …).
 * @dev EpochController stake sync is handled inside Vault for universe wiring ids;
 *      hooks are no-ops so stake moves do not require external calls.
 */
contract UniverseStackWiring is IVaultWiring {
    bytes32 public immutable override wiringId;

    constructor(bytes32 _wiringId) {
        wiringId = _wiringId;
    }

    function onStakeJoined(address, uint256, uint256) external pure override {}

    function onStakeLeft(address, uint256, uint256) external pure override {}

    function onRewardsReceived(address, uint256, uint256) external pure override {}
}
