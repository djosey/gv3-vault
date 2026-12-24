// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IVaultFactory
 * @notice Fee configuration and vault lifecycle views for Vault clones.
 */
interface IVaultFactory {
    enum VaultStatus {
        Pending,
        Approved,
        Removed,
        Unwinding
    }

    /// @notice Governance-marked wind-down before factory removal (blocks new deposits).
    function beginVaultUnwind(address vault) external;

    function vaultStatus(address vault) external view returns (VaultStatus);

    function treasury() external view returns (address);

    function feeRouter() external view returns (address);

    function feeIncreaseTimelockEpochs() external view returns (uint256);

    function maxEntryManagerBps() external view returns (uint16);
    function maxExitVaultBps() external view returns (uint16);
    function maxInjectionManagerBps() external view returns (uint16);
    function maxManagementManagerBps() external view returns (uint16);

    function effectiveEntryDaoBps() external view returns (uint16);
    function effectiveEntryBurnBps() external view returns (uint16);

    function effectiveExitDaoBps() external view returns (uint16);
    function effectiveExitBurnBps() external view returns (uint16);

    function effectiveInjectionDaoBps() external view returns (uint16);
    function effectiveInjectionBurnBps() external view returns (uint16);
    function effectiveMaxInjectionManagerBps() external view returns (uint16);

    function effectiveManagementDaoBps() external view returns (uint16);
    function effectiveManagementBurnBps() external view returns (uint16);
    function effectiveMaxManagementManagerBps() external view returns (uint16);
}
