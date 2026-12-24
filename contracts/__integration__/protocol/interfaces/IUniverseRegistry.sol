// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @notice On-chain registry of universe epoch stacks and protocol vault index.
 */
interface IUniverseRegistry {
    struct UniverseEntry {
        string universeId;
        bytes32 wiringId;
        address epochController;
        address rewardsPool;
        address vaultFactory;
        string projectRoot;
        bool enabled;
    }

    event UniverseAdded(
        string universeId,
        bytes32 wiringId,
        address epochController,
        address rewardsPool,
        address vaultFactory
    );
    event UniverseEnabledUpdated(string universeId, bool enabled);
    event FactoryAuthorized(address factory, bool authorized);
    event VaultRecorded(address indexed vault, address indexed homeFactory);
    event VaultMigratedToUniverse(address indexed vault, string universeId);

    function registerFactory(address factory, bool authorized) external;

    function addUniverse(
        string calldata universeId,
        address epochController,
        address rewardsPool,
        address vaultFactory,
        string calldata projectRoot
    ) external;

    function setUniverseEnabled(string calldata universeId, bool enabled) external;

    function recordVault(address vault, address homeFactory) external;

    function migrateAllVaultsToUniverse(string calldata universeId) external;

    function universeCount() external view returns (uint256);

    function getUniverse(uint256 index) external view returns (UniverseEntry memory);

    function getUniverseById(string calldata universeId) external view returns (UniverseEntry memory);

    function allVaultsLength() external view returns (uint256);

    function allVaults(uint256 index) external view returns (address);

    function authorizedFactories(address factory) external view returns (bool);

    function isRecordedVault(address vault) external view returns (bool);

    function vaultHomeFactory(address vault) external view returns (address);
}
