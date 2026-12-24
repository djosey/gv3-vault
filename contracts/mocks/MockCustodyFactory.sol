// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IVaultFactory.sol";

interface IVaultSleeveBind {
    function initSleeveModule(address module) external;
}

/**
 * @notice Test factory for custody-mode vaults: approved status, zero protocol fees.
 * @dev Lets vault unit tests bind a sleeve module without EpochController / RewardsPool.
 */
contract MockCustodyFactory is IVaultFactory {
    address public immutable treasuryAddr;

    constructor(address treasury_) {
        treasuryAddr = treasury_;
    }

    function bindSleeve(address vault, address module) external {
        IVaultSleeveBind(vault).initSleeveModule(module);
    }

    function vaultStatus(address) external pure override returns (VaultStatus) {
        return VaultStatus.Approved;
    }

    function treasury() external view override returns (address) {
        return treasuryAddr;
    }

    function feeRouter() external pure override returns (address) {
        return address(0);
    }

    function feeIncreaseTimelockEpochs() external pure override returns (uint256) {
        return 0;
    }

    function maxEntryManagerBps() external pure override returns (uint16) {
        return 10000;
    }

    function maxExitVaultBps() external pure override returns (uint16) {
        return 10000;
    }

    function maxInjectionManagerBps() external pure override returns (uint16) {
        return 10000;
    }

    function maxManagementManagerBps() external pure override returns (uint16) {
        return 10000;
    }

    function effectiveEntryDaoBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveEntryBurnBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveExitDaoBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveExitBurnBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveInjectionDaoBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveInjectionBurnBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveMaxInjectionManagerBps() external pure override returns (uint16) {
        return 10000;
    }

    function effectiveManagementDaoBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveManagementBurnBps() external pure override returns (uint16) {
        return 0;
    }

    function effectiveMaxManagementManagerBps() external pure override returns (uint16) {
        return 10000;
    }

    function beginVaultUnwind(address) external pure override {}
}
