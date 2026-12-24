// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IUniverseRegistryOps {
    struct UniverseEntry {
        string universeId;
        bytes32 wiringId;
        address epochController;
        address rewardsPool;
        address vaultFactory;
        string projectRoot;
        bool enabled;
    }

    function universeCount() external view returns (uint256);
    function getUniverse(uint256 index) external view returns (UniverseEntry memory);
}

interface IVaultFactoryPeerOps {
    function registerExternalVault(address vaultAddress) external;
    function deregisterExternalVault(address vaultAddress) external;
}

/// @dev Registry peer register/deregister loops extracted to keep VaultFactory under EIP-170.
library VaultFactoryRegistryOps {
    function syncForeignStacks(
        address universeRegistry,
        address thisFactory,
        address vaultAddress,
        bool registerVault
    ) external {
        if (universeRegistry == address(0)) {
            return;
        }
        IUniverseRegistryOps reg = IUniverseRegistryOps(universeRegistry);
        uint256 n = reg.universeCount();
        for (uint256 i = 0; i < n; i++) {
            IUniverseRegistryOps.UniverseEntry memory entry = reg.getUniverse(i);
            if (!entry.enabled) {
                continue;
            }
            if (entry.vaultFactory == thisFactory) {
                continue;
            }
            IVaultFactoryPeerOps peer = IVaultFactoryPeerOps(entry.vaultFactory);
            if (registerVault) {
                peer.registerExternalVault(vaultAddress);
            } else {
                peer.deregisterExternalVault(vaultAddress);
            }
        }
    }
}