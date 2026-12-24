// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./interfaces/IVaultWiring.sol";

/**
 * @title Gv3VaultWiring
 * @notice Marker wiring adapter for the default GV3 epoch/rewards program.
 * @dev EpochController stake sync is handled inside Vault for the default wiring id;
 *      hooks here are no-ops so moves involving gv3 do not require external calls.
 */
contract Gv3VaultWiring is IVaultWiring {
    bytes32 public immutable override wiringId;

    constructor(bytes32 _wiringId) {
        wiringId = _wiringId;
    }

    function onStakeJoined(address, uint256, uint256) external pure override {}

    function onStakeLeft(address, uint256, uint256) external pure override {}

    function onRewardsReceived(address, uint256, uint256) external pure override {}
}
