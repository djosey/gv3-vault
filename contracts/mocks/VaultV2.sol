// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../Vault.sol";

/**
 * @title VaultV2
 * @notice Beacon upgrade target for tests; appends one storage slot only.
 */
contract VaultV2 is Vault {
    uint256 public beaconVersion;

    function setBeaconVersion(uint256 version) external onlyOwner {
        beaconVersion = version;
    }
}
