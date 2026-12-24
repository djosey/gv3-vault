// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/IUniverseRegistry.sol";

interface IVaultFactoryMigrate {
    function migrateVaultToUniverse(address vaultAddress, string calldata universeId) external;
}

/**
 * @title UniverseRegistry
 * @notice Governance-owned list of universe stacks and global vault index for sleeve migration.
 */
contract UniverseRegistry is Ownable, IUniverseRegistry {
    error UniverseExists();
    error UniverseNotFound();
    error InvalidAddress();
    error FactoryNotAuthorized();
    error VaultAlreadyRecorded();
    error InvalidUniverse();

    UniverseEntry[] private _universes;
    mapping(bytes32 => uint256) private _universeIdHashToIndexPlusOne;

    mapping(address => bool) public authorizedFactories;
    address[] private _allVaults;
    mapping(address => bool) public isRecordedVault;
    mapping(address => address) public vaultHomeFactory;

    function registerFactory(address factory, bool authorized) external onlyOwner {
        if (factory == address(0)) revert InvalidAddress();
        authorizedFactories[factory] = authorized;
        emit FactoryAuthorized(factory, authorized);
    }

    function addUniverse(
        string calldata universeId,
        address epochController,
        address rewardsPool,
        address vaultFactory,
        string calldata projectRoot
    ) external onlyOwner {
        if (bytes(universeId).length == 0) revert InvalidUniverse();
        if (epochController == address(0) || rewardsPool == address(0) || vaultFactory == address(0)) {
            revert InvalidAddress();
        }
        if (bytes(projectRoot).length == 0) revert InvalidUniverse();

        bytes32 idHash = keccak256(bytes(universeId));
        if (_universeIdHashToIndexPlusOne[idHash] != 0) revert UniverseExists();

        bytes32 wiringId = keccak256(abi.encodePacked("universe:", universeId));
        _universes.push(
            UniverseEntry({
                universeId: universeId,
                wiringId: wiringId,
                epochController: epochController,
                rewardsPool: rewardsPool,
                vaultFactory: vaultFactory,
                projectRoot: projectRoot,
                enabled: true
            })
        );
        _universeIdHashToIndexPlusOne[idHash] = _universes.length;
        emit UniverseAdded(universeId, wiringId, epochController, rewardsPool, vaultFactory);
    }

    function setUniverseEnabled(string calldata universeId, bool enabled) external onlyOwner {
        UniverseEntry storage entry = _universeStorage(universeId);
        entry.enabled = enabled;
        emit UniverseEnabledUpdated(universeId, enabled);
    }

    function recordVault(address vault, address homeFactory) external {
        if (!authorizedFactories[msg.sender]) revert FactoryNotAuthorized();
        if (vault == address(0) || homeFactory == address(0)) revert InvalidAddress();
        if (isRecordedVault[vault]) revert VaultAlreadyRecorded();
        isRecordedVault[vault] = true;
        vaultHomeFactory[vault] = homeFactory;
        _allVaults.push(vault);
        emit VaultRecorded(vault, homeFactory);
    }

    function migrateAllVaultsToUniverse(string calldata universeId) external onlyOwner {
        _universeStorage(universeId);
        uint256 n = _allVaults.length;
        for (uint256 i = 0; i < n; i++) {
            address vault = _allVaults[i];
            address homeFactory = vaultHomeFactory[vault];
            IVaultFactoryMigrate(homeFactory).migrateVaultToUniverse(vault, universeId);
            emit VaultMigratedToUniverse(vault, universeId);
        }
    }

    function universeCount() external view returns (uint256) {
        return _universes.length;
    }

    function getUniverse(uint256 index) external view returns (UniverseEntry memory) {
        return _universes[index];
    }

    function getUniverseById(string calldata universeId) external view returns (UniverseEntry memory) {
        return _universeStorage(universeId);
    }

    function allVaultsLength() external view returns (uint256) {
        return _allVaults.length;
    }

    function allVaults(uint256 index) external view returns (address) {
        return _allVaults[index];
    }

    function _universeStorage(string calldata universeId) internal view returns (UniverseEntry storage entry) {
        bytes32 idHash = keccak256(bytes(universeId));
        uint256 idxPlusOne = _universeIdHashToIndexPlusOne[idHash];
        if (idxPlusOne == 0) revert UniverseNotFound();
        entry = _universes[idxPlusOne - 1];
    }
}
