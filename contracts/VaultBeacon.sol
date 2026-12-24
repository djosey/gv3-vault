// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

/**
 * @title VaultBeacon
 * @notice Thin wrapper so Hardhat emits an artifact for beacon deployment scripts/tests.
 */
contract VaultBeacon is UpgradeableBeacon {
    constructor(address implementation, address initialOwner) UpgradeableBeacon(implementation) {
        _transferOwnership(initialOwner);
    }
}
