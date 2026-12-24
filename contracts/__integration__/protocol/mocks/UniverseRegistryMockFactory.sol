// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IUniverseRegistry.sol";

/// @dev Test helper for UniverseRegistry migration delegation.
contract UniverseRegistryMockFactory {
    IUniverseRegistry public immutable registry;
    mapping(address => string) public migrateCalls;

    constructor(address registry_) {
        registry = IUniverseRegistry(registry_);
    }

    function mockRecordVault(address vault) external {
        registry.recordVault(vault, address(this));
    }

    function migrateVaultToUniverse(address vaultAddress, string calldata universeId) external {
        migrateCalls[vaultAddress] = universeId;
    }
}
