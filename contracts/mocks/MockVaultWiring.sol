// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IVaultWiring.sol";

/// @dev Test/demonstration wiring adapter for stake mobility tests.
contract MockVaultWiring is IVaultWiring {
    bytes32 public immutable override wiringId;

    mapping(address => uint256) public joinedTotal;
    mapping(address => uint256) public leftTotal;

    constructor(bytes32 _wiringId) {
        wiringId = _wiringId;
    }

    function onStakeJoined(address vault, uint256 amount, uint256) external override {
        joinedTotal[vault] += amount;
    }

    function onStakeLeft(address vault, uint256 amount, uint256) external override {
        leftTotal[vault] += amount;
    }

    function onRewardsReceived(address, uint256, uint256) external pure override {}
}
