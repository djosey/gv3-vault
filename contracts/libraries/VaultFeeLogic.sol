// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "../interfaces/IVaultFactory.sol";
import "../interfaces/IEpochController.sol";
import "./FeeSplitLib.sol";
import "./VaultStorageTypes.sol";

interface IVault4626Fee {
    function asset() external view returns (address);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function totalAssets() external view returns (uint256);
}

interface IVaultERC20Fee {
    function totalSupply() external view returns (uint256);
}

/**
 * @dev Fee previews, owner-fee scheduling, and payout helpers for Vault.
 *      Invoked via delegatecall; `address(this)` is the vault.
 */
library VaultFeeLogic {
    using SafeERC20 for IERC20;

    uint8 public constant FEE_KIND_ENTRY = 0;
    uint8 public constant FEE_KIND_EXIT = 1;
    uint8 public constant FEE_KIND_INJECTION = 2;
    uint8 public constant FEE_KIND_MANAGEMENT = 3;

    event FeePaid(uint256 indexed epochId, address indexed feeRecipient, uint256 feeAmount);
    event FeeCollected(
        uint8 indexed kind,
        uint256 gross,
        uint256 burn,
        uint256 dao,
        uint256 manager,
        uint256 retained
    );
    event FeeIncreaseScheduled(uint8 indexed kind, uint16 newBps, uint256 effectiveEpoch);
    event OwnerFeeDecreased(uint8 indexed kind, uint16 newBps);

    struct PayoutFeeResult {
        uint256 totalFeesPaid;
        uint256 userDepositsPool;
    }

    struct ScheduleOwnerFeeResult {
        VaultStorageTypes.PendingOwnerFee pendingEntry;
        VaultStorageTypes.PendingOwnerFee pendingInjection;
        VaultStorageTypes.PendingOwnerFee pendingManagement;
    }

    struct SetOwnerFeeDecreaseResult {
        uint16 entryManagerBps;
        uint16 injectionManagerBps;
        uint16 managementManagerBps;
        uint16 exitVaultBps;
    }

    struct ApplyPendingOwnerFeesResult {
        uint16 entryManagerBps;
        uint16 injectionManagerBps;
        uint16 managementManagerBps;
    }

    function payoutFeeSplit(
        uint8 kind,
        uint256 gross,
        FeeSplitLib.Split memory s,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        uint256 totalFeesPaid,
        uint256 userDepositsPool
    ) external returns (PayoutFeeResult memory result) {
        return _payoutFeeSplit(
            kind,
            gross,
            s,
            factory,
            feeRecipient,
            epochController,
            totalFeesPaid,
            userDepositsPool
        );
    }

    function chargeExitFees(
        uint256 gross,
        FeeSplitLib.Split memory split,
        bool feesEnabled,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        uint256 totalFeesPaid,
        uint256 userDepositsPool
    ) external returns (PayoutFeeResult memory result) {
        result.totalFeesPaid = totalFeesPaid;
        result.userDepositsPool = userDepositsPool;
        if (feesEnabled) {
            return _payoutFeeSplit(
                FEE_KIND_EXIT,
                gross,
                split,
                factory,
                feeRecipient,
                epochController,
                totalFeesPaid,
                userDepositsPool
            );
        }
    }

    function exitFeeNet(
        uint256 gross,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps
    ) external view returns (uint256 toReceiver, FeeSplitLib.Split memory split) {
        toReceiver = gross;
        if (!feesEnabled) {
            return (toReceiver, split);
        }
        IVaultFactory factoryRef = IVaultFactory(factory);
        split = FeeSplitLib.computeFourLeg(
            gross,
            factoryRef.effectiveExitBurnBps(),
            factoryRef.effectiveExitDaoBps(),
            0,
            exitVaultBps
        );
        require(split.net > 0, "Vault: fee exceeds withdraw");
        toReceiver = split.net;
    }

    function previewDepositShares(
        uint256 assets,
        bool feesEnabled,
        address factory,
        uint16 effectiveEntryManagerBps
    ) external view returns (uint256) {
        if (!feesEnabled) {
            return IVault4626Fee(address(this)).convertToShares(assets);
        }
        IVaultFactory factoryRef = IVaultFactory(factory);
        FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
            assets,
            factoryRef.effectiveEntryBurnBps(),
            factoryRef.effectiveEntryDaoBps(),
            effectiveEntryManagerBps,
            0
        );
        if (split.net == 0) return 0;
        return IVault4626Fee(address(this)).convertToShares(split.net);
    }

    function previewRedeemAssets(
        uint256 shares,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps
    ) external view returns (uint256) {
        uint256 gross = IVault4626Fee(address(this)).convertToAssets(shares);
        if (!feesEnabled) {
            return gross;
        }
        IVaultFactory factoryRef = IVaultFactory(factory);
        FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
            gross,
            factoryRef.effectiveExitBurnBps(),
            factoryRef.effectiveExitDaoBps(),
            0,
            exitVaultBps
        );
        return split.net;
    }

    function previewWithdrawShares(
        uint256 assets,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps
    ) external view returns (uint256) {
        if (!feesEnabled) {
            return _convertToSharesHelper(assets, Math.Rounding.Up);
        }
        IVaultFactory factoryRef = IVaultFactory(factory);
        uint16 totalFeeBps = factoryRef.effectiveExitBurnBps()
            + factoryRef.effectiveExitDaoBps()
            + exitVaultBps;
        if (totalFeeBps >= 10000) return type(uint256).max;
        uint256 gross = (assets * 10000 + (10000 - totalFeeBps) - 1) / (10000 - totalFeeBps);
        return _convertToSharesHelper(gross, Math.Rounding.Up);
    }

    function effectiveOwnerBps(
        VaultStorageTypes.PendingOwnerFee storage pending,
        uint16 active,
        IEpochController epochController
    ) external view returns (uint16) {
        if (pending.effectiveEpoch == 0) return active;
        if (epochController.currentEpochId() >= pending.effectiveEpoch) return pending.valueBps;
        return active;
    }

    function scheduleOwnerFeeIncrease(
        uint8 kind,
        uint16 newBps,
        address factory,
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntry,
        VaultStorageTypes.PendingOwnerFee storage pendingInjection,
        VaultStorageTypes.PendingOwnerFee storage pendingManagement,
        IEpochController epochController
    ) external returns (ScheduleOwnerFeeResult memory result) {
        uint256 effectiveEpoch = epochController.currentEpochId() + IVaultFactory(factory).feeIncreaseTimelockEpochs();
        result.pendingEntry = pendingEntry;
        result.pendingInjection = pendingInjection;
        result.pendingManagement = pendingManagement;
        if (kind == FEE_KIND_ENTRY) {
            if (newBps <= entryManagerBps || newBps > IVaultFactory(factory).maxEntryManagerBps()) revert("Vault: bad fee");
            if (pendingEntry.effectiveEpoch != 0) revert("Vault: pending fee");
            pendingEntry.valueBps = newBps;
            pendingEntry.effectiveEpoch = effectiveEpoch;
            result.pendingEntry = pendingEntry;
        } else if (kind == FEE_KIND_INJECTION) {
            if (newBps <= injectionManagerBps || newBps > IVaultFactory(factory).effectiveMaxInjectionManagerBps()) revert("Vault: bad fee");
            if (pendingInjection.effectiveEpoch != 0) revert("Vault: pending fee");
            pendingInjection.valueBps = newBps;
            pendingInjection.effectiveEpoch = effectiveEpoch;
            result.pendingInjection = pendingInjection;
        } else if (kind == FEE_KIND_MANAGEMENT) {
            if (newBps <= managementManagerBps || newBps > IVaultFactory(factory).effectiveMaxManagementManagerBps()) revert("Vault: bad fee");
            if (pendingManagement.effectiveEpoch != 0) revert("Vault: pending fee");
            pendingManagement.valueBps = newBps;
            pendingManagement.effectiveEpoch = effectiveEpoch;
            result.pendingManagement = pendingManagement;
        } else {
            revert("Vault: bad fee kind");
        }
        emit FeeIncreaseScheduled(kind, newBps, effectiveEpoch);
    }

    function setOwnerFeeDecrease(
        uint8 kind,
        uint16 newBps,
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        uint16 exitVaultBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntry,
        VaultStorageTypes.PendingOwnerFee storage pendingInjection,
        VaultStorageTypes.PendingOwnerFee storage pendingManagement
    ) external returns (SetOwnerFeeDecreaseResult memory result) {
        result.entryManagerBps = entryManagerBps;
        result.injectionManagerBps = injectionManagerBps;
        result.managementManagerBps = managementManagerBps;
        result.exitVaultBps = exitVaultBps;
        if (kind == FEE_KIND_ENTRY) {
            if (newBps > entryManagerBps) revert("Vault: not decrease");
            result.entryManagerBps = newBps;
            _clearPending(pendingEntry);
        } else if (kind == FEE_KIND_INJECTION) {
            if (newBps > injectionManagerBps) revert("Vault: not decrease");
            result.injectionManagerBps = newBps;
            _clearPending(pendingInjection);
        } else if (kind == FEE_KIND_MANAGEMENT) {
            if (newBps > managementManagerBps) revert("Vault: not decrease");
            result.managementManagerBps = newBps;
            _clearPending(pendingManagement);
        } else if (kind == FEE_KIND_EXIT) {
            if (newBps > exitVaultBps) revert("Vault: not decrease");
            result.exitVaultBps = newBps;
        } else {
            revert("Vault: bad fee kind");
        }
        emit OwnerFeeDecreased(kind, newBps);
    }

    function applyPendingOwnerFees(
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntry,
        VaultStorageTypes.PendingOwnerFee storage pendingInjection,
        VaultStorageTypes.PendingOwnerFee storage pendingManagement,
        IEpochController epochController
    ) external returns (ApplyPendingOwnerFeesResult memory result) {
        result.entryManagerBps = _applyPendingOwnerLeg(entryManagerBps, pendingEntry, epochController);
        result.injectionManagerBps = _applyPendingOwnerLeg(injectionManagerBps, pendingInjection, epochController);
        result.managementManagerBps = _applyPendingOwnerLeg(managementManagerBps, pendingManagement, epochController);
    }

    function _convertToSharesHelper(uint256 assets, Math.Rounding rounding) private view returns (uint256) {
        uint256 supply = IVaultERC20Fee(address(this)).totalSupply();
        if (supply == 0) {
            return assets;
        }
        return Math.mulDiv(assets, supply, IVault4626Fee(address(this)).totalAssets() + 1, rounding);
    }

    function _clearPending(VaultStorageTypes.PendingOwnerFee storage pending) private {
        pending.valueBps = 0;
        pending.effectiveEpoch = 0;
    }

    function _applyPendingOwnerLeg(
        uint16 active,
        VaultStorageTypes.PendingOwnerFee storage pending,
        IEpochController epochController
    ) private returns (uint16) {
        if (pending.effectiveEpoch == 0) return active;
        if (epochController.currentEpochId() < pending.effectiveEpoch) return active;
        uint16 value = pending.valueBps;
        _clearPending(pending);
        return value;
    }

    function _payoutFeeSplit(
        uint8 kind,
        uint256 gross,
        FeeSplitLib.Split memory s,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        uint256 totalFeesPaid,
        uint256 userDepositsPool
    ) private returns (PayoutFeeResult memory result) {
        result.totalFeesPaid = totalFeesPaid;
        result.userDepositsPool = userDepositsPool;

        address token = IVault4626Fee(address(this)).asset();
        if (s.burn > 0) {
            ERC20Burnable(token).burn(s.burn);
        }
        if (s.dao > 0) {
            address treasury = IVaultFactory(factory).treasury();
            require(treasury != address(0), "Vault: treasury unset");
            IERC20(token).safeTransfer(treasury, s.dao);
        }
        if (s.manager > 0 && feeRecipient != address(0)) {
            IERC20(token).safeTransfer(feeRecipient, s.manager);
            result.totalFeesPaid += s.manager;
            emit FeePaid(epochController.currentEpochId(), feeRecipient, s.manager);
        }
        if (s.retained > 0) {
            result.userDepositsPool += s.retained;
        }
        emit FeeCollected(kind, gross, s.burn, s.dao, s.manager, s.retained);
    }
}
