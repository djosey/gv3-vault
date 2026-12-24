// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IEpochController.sol";
import "../interfaces/IVaultFactory.sol";
import "./VaultLogic.sol";
import "./VaultStorageTypes.sol";
import "./FeeSplitLib.sol";
import "./VaultFeeLogic.sol";

interface IVault4626Lite {
    function convertToAssets(uint256 shares) external view returns (uint256);
}

interface IVaultERC20Lite {
    function balanceOf(address account) external view returns (uint256);
}

/**
 * @dev External library (delegatecall-linked from Vault) for universe-sleeve paths.
 *      Keeps Vault implementation bytecode under the EIP-170 limit.
 */
library VaultSleeveLogic {
    error Sleeve__BadAdapter();
    error Sleeve__UnknownSleeve();
    error Sleeve__MoveStakeBeforeDisable();
    error Sleeve__SleeveDisabled();

    event UniverseSleeveJoined(bytes32 indexed wiringId, address indexed epochController, address indexed rewardsPool, string projectRoot);
    event UniverseSleeveEnabledUpdated(bytes32 indexed wiringId, bool enabled);

    struct SettleSleeveScalars {
        uint256 totalQueuedAssets;
        uint256 lastActivatedEpochId;
        uint256 wiringQueuedStake;
        uint256 activatedStakePool;
        uint256 wiringActivatedStake;
        uint256 lastReportedActivatedStake;
    }

    function pinSleeveActivationEpoch(
        IEpochController sleeveCtrl,
        uint256 existingPinnedEpoch
    ) external view returns (uint256 pinnedEpoch) {
        if (existingPinnedEpoch > 0) {
            return existingPinnedEpoch;
        }
        uint256 currentEpochId = sleeveCtrl.currentEpochId();
        pinnedEpoch = currentEpochId == 0 ? 1 : currentEpochId + 1;
        if (sleeveCtrl.isRegistered(address(this))) {
            uint256 registrationFloor = sleeveCtrl.vaultRegistrationEpoch(address(this)) + 1;
            if (registrationFloor > pinnedEpoch) {
                pinnedEpoch = registrationFloor;
            }
        }
    }

    function settleSleeveQueuedActivationScalars(
        uint256 globalTotalQueuedAssets,
        uint256 wiringQueuedStakeIn,
        uint256 activateAmount,
        uint256 qEpoch,
        uint256 lastAct,
        uint256 activatedStakePoolIn,
        uint256 wiringActivatedStakeIn,
        bool globalReporting,
        uint256 lastReported,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController sleeveCtrl
    ) external returns (SettleSleeveScalars memory out) {
        if (activateAmount == 0) {
            return out;
        }
        VaultLogic.SettleQueuedActivationResult memory result = VaultLogic.settleQueuedActivation(
            globalTotalQueuedAssets,
            wiringQueuedStakeIn,
            activateAmount,
            qEpoch,
            lastAct,
            activatedStakePoolIn,
            wiringActivatedStakeIn,
            globalReporting,
            lastReported,
            stakeCheckpoints,
            sleeveCtrl
        );
        out.totalQueuedAssets = result.totalQueuedAssets;
        out.wiringQueuedStake = result.wiringQueuedStake;
        out.activatedStakePool = result.activatedStakePool;
        out.wiringActivatedStake = result.gv3ActivatedStake;
        out.lastReportedActivatedStake = result.lastReportedActivatedStake;
        out.lastActivatedEpochId = result.lastActivatedEpochId;
    }

    function registerSleeve(
        bytes32 wiringId,
        address controller,
        address pool,
        string memory projectRoot,
        address adapter,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(address => bytes32) storage controllerToSleeve,
        mapping(address => bytes32) storage poolToSleeve,
        bytes32[] storage sleeveIdList,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled
    ) external {
        if (adapter == address(0)) revert Sleeve__BadAdapter();
        universeSleeves[wiringId] = VaultStorageTypes.UniverseSleeve({
            epochController: controller,
            rewardsPool: pool,
            projectRoot: projectRoot,
            enabled: true
        });
        controllerToSleeve[controller] = wiringId;
        poolToSleeve[pool] = wiringId;
        sleeveIdList.push(wiringId);
        VaultLogic.registerWiringAdapter(wiringId, adapter, wirings, wiringEnabled);
        emit UniverseSleeveJoined(wiringId, controller, pool, projectRoot);
    }

    function setSleeveEnabledState(
        bytes32 wiringId,
        bool enabled,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => bool) storage wiringEnabled,
        mapping(bytes32 => uint256) storage wiringActivatedStake,
        uint256 queuedAmount
    ) external {
        if (universeSleeves[wiringId].epochController == address(0)) revert Sleeve__UnknownSleeve();
        if (!enabled && (wiringActivatedStake[wiringId] > 0 || queuedAmount > 0)) {
            revert Sleeve__MoveStakeBeforeDisable();
        }
        universeSleeves[wiringId].enabled = enabled;
        wiringEnabled[wiringId] = enabled;
        emit UniverseSleeveEnabledUpdated(wiringId, enabled);
    }

    function syncSleeveControllerReporting(
        uint256 stake,
        uint256 prev,
        IEpochController ctrl
    ) external returns (uint256 newLastReported) {
        newLastReported = prev;
        if (prev != stake) {
            uint256 eff = ctrl.currentEpochId();
            ctrl.recordVaultActivatedStakeDelta(eff, prev, stake);
            newLastReported = stake;
        }
    }

    function epochEndStakeForCaller(
        mapping(address => bytes32) storage poolToSleeve,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => VaultStorageTypes.StakeCheckpoint[]) storage sleeveStakeCheckpoints,
        VaultStorageTypes.StakeCheckpoint[] storage primaryStakeCheckpoints,
        bytes32 defaultWiringId,
        address sender,
        IEpochController primaryController,
        uint256 epochId
    ) external view returns (uint256) {
        bytes32 wiringId = poolToSleeve[sender];
        if (wiringId == bytes32(0)) {
            return VaultLogic.epochEndStake(primaryController, primaryStakeCheckpoints, epochId);
        }
        bool isPrimary = wiringId == defaultWiringId;
        VaultStorageTypes.StakeCheckpoint[] storage checkpoints = isPrimary
            ? primaryStakeCheckpoints
            : sleeveStakeCheckpoints[wiringId];
        address controller = isPrimary
            ? address(primaryController)
            : universeSleeves[wiringId].epochController;
        return VaultLogic.epochEndStake(IEpochController(controller), checkpoints, epochId);
    }

    function globalReportingForCaller(
        mapping(address => bytes32) storage poolToSleeve,
        mapping(bytes32 => bool) storage sleeveGlobalReporting,
        bool primaryGlobalReporting,
        bytes32 defaultWiringId,
        address sender
    ) external view returns (bool) {
        bytes32 wiringId = poolToSleeve[sender];
        if (wiringId == bytes32(0)) {
            return primaryGlobalReporting;
        }
        if (wiringId == defaultWiringId) {
            return primaryGlobalReporting;
        }
        return sleeveGlobalReporting[wiringId];
    }

    function joinGlobalStakeAccountingForSleeve(
        bytes32 wiringId,
        mapping(bytes32 => uint256) storage wiringActivatedStake,
        IEpochController controller
    ) external returns (bool globalReporting, uint256 lastReported, uint256 stake, uint256 effectiveEpoch) {
        VaultLogic.JoinGlobalStakeResult memory result = VaultLogic.joinGlobalStakeAccounting(
            wiringActivatedStake[wiringId],
            controller
        );
        return (result.globalReporting, result.lastReportedActivatedStake, result.stake, result.effectiveEpoch);
    }

    function leaveGlobalStakeAccountingForSleeve(
        uint256 lastReportedIn,
        IEpochController controller
    ) external returns (bool globalReporting, uint256 lastReported, uint256 stake, uint256 effectiveEpoch) {
        VaultLogic.LeaveGlobalStakeResult memory result = VaultLogic.leaveGlobalStakeAccounting(
            lastReportedIn,
            controller
        );
        return (result.globalReporting, result.lastReportedActivatedStake, result.stake, result.effectiveEpoch);
    }

    struct MoveActivatedStakeResult {
        uint256 lastReportedActivatedStake;
        bool syncFrom;
        bool syncTo;
    }

    function moveActivatedStakeScalars(
        bytes32 fromWiring,
        bytes32 toWiring,
        uint256 amount,
        bytes32 defaultWiringId,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled,
        mapping(bytes32 => uint256) storage wiringActivatedStake,
        mapping(bytes32 => bool) storage sleeveGlobalReporting,
        VaultStorageTypes.StakeCheckpoint[] storage primaryStakeCheckpoints,
        IEpochController fromCtrl,
        IEpochController toCtrl
    ) external returns (MoveActivatedStakeResult memory out) {
        out.lastReportedActivatedStake = VaultLogic.moveActivatedStake(
            VaultLogic.MoveActivatedStakeParams({
                fromWiring: fromWiring,
                toWiring: toWiring,
                amount: amount,
                defaultWiringId: defaultWiringId,
                gv3ActivatedStake: wiringActivatedStake[defaultWiringId],
                globalReporting: globalReporting,
                lastReportedActivatedStake: lastReportedActivatedStake
            }),
            wirings,
            wiringEnabled,
            wiringActivatedStake,
            primaryStakeCheckpoints,
            fromCtrl
        );
        out.syncFrom = fromWiring != defaultWiringId &&
            universeSleeves[fromWiring].epochController != address(0) &&
            _sleeveGlobalReportingFlag(fromWiring, defaultWiringId, globalReporting, sleeveGlobalReporting);
        out.syncTo = toWiring != defaultWiringId &&
            toWiring != fromWiring &&
            universeSleeves[toWiring].epochController != address(0) &&
            _sleeveGlobalReportingFlag(toWiring, defaultWiringId, globalReporting, sleeveGlobalReporting);
    }

    function _sleeveGlobalReportingFlag(
        bytes32 wiringId,
        bytes32 defaultWiringId,
        bool primaryGlobalReporting,
        mapping(bytes32 => bool) storage sleeveGlobalReporting
    ) private view returns (bool) {
        if (wiringId == defaultWiringId) {
            return primaryGlobalReporting;
        }
        return sleeveGlobalReporting[wiringId];
    }

    function queueExistingDepositPrimary(
        address user,
        uint256 assets,
        bool depositsPaused,
        uint256 minDeposit,
        uint256 lastActivatedEpochId,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake,
        uint256 wiringActivatedStake,
        uint256 queuedActivationEpoch,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController,
        mapping(address => uint256) storage queuedAssets_,
        mapping(address => uint256) storage userQueueForEpoch,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) external returns (VaultLogic.QueueExistingDepositResult memory) {
        return VaultLogic.queueExistingDepositDirect(
            user,
            assets,
            depositsPaused,
            minDeposit,
            lastActivatedEpochId,
            userDepositsPool,
            activatedStakePool,
            totalQueuedAssets,
            wiringQueuedStake,
            wiringActivatedStake,
            queuedActivationEpoch,
            globalReporting,
            lastReportedActivatedStake,
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            epochController,
            queuedAssets_,
            userQueueForEpoch,
            stakeCheckpoints
        );
    }

    struct DepositFlowResult {
        VaultLogic.DepositCoreResult deposited;
        uint256 currentEpochId;
    }

    function depositFlow(
        address caller,
        address receiver,
        uint256 assets,
        uint256 shares,
        bool depositsPaused,
        uint256 minDeposit,
        bool depositsEnabled,
        bool feesEnabled,
        address factory,
        uint16 entryManagerBps,
        address feeRecipient,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedInAllSleeves,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController
    ) external returns (DepositFlowResult memory out) {
        out.deposited = VaultLogic.depositCore(
            caller,
            receiver,
            assets,
            shares,
            depositsPaused,
            minDeposit,
            depositsEnabled,
            feesEnabled,
            factory,
            entryManagerBps,
            feeRecipient,
            totalFeesPaid,
            userDepositsPool,
            activatedStakePool,
            totalQueuedInAllSleeves,
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            epochController
        );
        out.currentEpochId = address(epochController) == address(0) ? 0 : epochController.currentEpochId();
    }

    struct AccrueManagementFeeFlowResult {
        uint256 lastManagementFeeEpoch;
        VaultLogic.PayoutFeeResult feeResult;
        uint256 userDepositsPool;
        VaultLogic.ActivatedStakeMutation stakeResult;
    }

    struct ManagementFeeAccrualPlan {
        FeeSplitLib.Split split;
        uint256 totalFee;
        uint256 remainingFromActivated;
        uint256 newUserDepositsPool;
    }

    function planManagementFeeAccrual(
        uint256 base,
        address factory,
        uint16 effectiveManagementManagerBps,
        uint256 userDepositsPoolIn
    ) external view returns (ManagementFeeAccrualPlan memory plan) {
        if (base == 0) {
            return plan;
        }
        IVaultFactory factoryRef = IVaultFactory(factory);
        plan.split = FeeSplitLib.computeFourLeg(
            base,
            factoryRef.effectiveManagementBurnBps(),
            factoryRef.effectiveManagementDaoBps(),
            effectiveManagementManagerBps,
            0
        );
        plan.totalFee = plan.split.burn + plan.split.dao + plan.split.manager;
        if (plan.totalFee == 0) {
            return plan;
        }
        plan.newUserDepositsPool = userDepositsPoolIn;
        plan.remainingFromActivated = plan.totalFee;
        if (plan.remainingFromActivated > 0 && plan.newUserDepositsPool > 0) {
            uint256 fromIdle = plan.remainingFromActivated > plan.newUserDepositsPool
                ? plan.newUserDepositsPool
                : plan.remainingFromActivated;
            plan.newUserDepositsPool -= fromIdle;
            plan.remainingFromActivated -= fromIdle;
        }
    }

    function payoutManagementFeeAccrual(
        uint256 base,
        FeeSplitLib.Split memory split,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        uint256 totalFeesPaidIn,
        uint256 userDepositsPoolIn
    ) external returns (VaultFeeLogic.PayoutFeeResult memory) {
        return VaultFeeLogic.payoutFeeSplit(
            VaultFeeLogic.FEE_KIND_MANAGEMENT,
            base,
            split,
            factory,
            feeRecipient,
            epochController,
            totalFeesPaidIn,
            userDepositsPoolIn
        );
    }

    function totalStakeAtManagementFeeEpoch(
        bytes32[] storage sleeveIdList,
        bytes32 defaultWiringId,
        IEpochController primaryController,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => VaultStorageTypes.StakeCheckpoint[]) storage sleeveStakeCheckpoints,
        VaultStorageTypes.StakeCheckpoint[] storage primaryCheckpoints,
        uint256 primaryEpochId
    ) external view returns (uint256 sum) {
        uint256 closeTime = primaryController.epochClosedAt(primaryEpochId);
        if (closeTime == 0) {
            closeTime = primaryController.epochEndTime(primaryEpochId);
        }
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            IEpochController ctrl = IEpochController(universeSleeves[wiringId].epochController);
            bool isPrimary = wiringId == defaultWiringId;
            uint256 lookupEpoch = isPrimary ? primaryEpochId : ctrl.getEpochIdAtTimestamp(closeTime);
            VaultStorageTypes.StakeCheckpoint[] storage checkpoints = isPrimary
                ? primaryCheckpoints
                : sleeveStakeCheckpoints[wiringId];
            sum += VaultLogic.stakeAtEpochClose(checkpoints, lookupEpoch);
        }
    }

    function accrueManagementFeeFlow(
        uint256 epochId,
        uint256 stakeBase,
        address factory,
        uint16 effectiveManagementManagerBps,
        address feeRecipient,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) external returns (AccrueManagementFeeFlowResult memory out) {
        (out.lastManagementFeeEpoch, out.feeResult, out.userDepositsPool, out.stakeResult) = VaultLogic
            .accrueManagementFeeScalars(
                epochId,
                stakeBase,
                factory,
                effectiveManagementManagerBps,
                feeRecipient,
                totalFeesPaid,
                userDepositsPool,
                activatedStakePool,
                gv3ActivatedStake,
                globalReporting,
                lastReportedActivatedStake,
                rewardsReserve,
                streamLocked,
                streamEnd,
                streamLastCrystallized,
                epochController,
                stakeCheckpoints
            );
    }

    function onRewardsReceivedFlow(
        uint256 epochId,
        uint256 amount,
        bool feesEnabled,
        address factory,
        uint16 injectionManagerBps,
        address feeRecipient,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 rewardsReserve,
        uint256 rewardUnlockDuration,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController
    ) external returns (VaultLogic.ProcessInjectionResult memory) {
        return VaultLogic.processInjectionScalars(
            epochId,
            amount,
            feesEnabled,
            factory,
            injectionManagerBps,
            feeRecipient,
            totalFeesPaid,
            userDepositsPool,
            rewardsReserve,
            rewardUnlockDuration,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            epochController
        );
    }

    function onRewardsReceivedImmediateFlow(
        uint256 epochId,
        uint256 amount,
        bool feesEnabled,
        address factory,
        uint16 injectionManagerBps,
        address feeRecipient,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController
    ) external returns (VaultLogic.ProcessInjectionResult memory result) {
        IVaultFactory factoryRef = IVaultFactory(factory);
        FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
            amount,
            feesEnabled ? factoryRef.effectiveInjectionBurnBps() : 0,
            feesEnabled ? factoryRef.effectiveInjectionDaoBps() : 0,
            feesEnabled ? injectionManagerBps : 0,
            0
        );
        result.feeResult.totalFeesPaid = totalFeesPaid;
        result.feeResult.userDepositsPool = userDepositsPool;
        if (feesEnabled) {
            VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.payoutFeeSplit(
                2,
                amount,
                split,
                factory,
                feeRecipient,
                epochController,
                totalFeesPaid,
                userDepositsPool
            );
            result.feeResult.totalFeesPaid = paid.totalFeesPaid;
            result.feeResult.userDepositsPool = paid.userDepositsPool;
        } else {
            split.net = amount;
        }

        result.feeResult.userDepositsPool += split.net;
        result.rewardsReserve = rewardsReserve;
        result.stream = VaultLogic.StreamSnapshot({
            streamLocked: streamLocked,
            streamEnd: streamEnd,
            streamLastCrystallized: streamLastCrystallized
        });
    }

    function withdrawActivatedStakeFlow(
        uint256 amount,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 userDepositsPool,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (VaultLogic.WithdrawActivatedStakeResult memory) {
        return VaultLogic.withdrawActivatedStakeCore(
            amount,
            activatedStakePool,
            gv3ActivatedStake,
            userDepositsPool,
            globalReporting,
            lastReportedActivatedStake,
            stakeCheckpoints,
            epochController
        );
    }

    function completeRedeemAfterBurnFlow(
        address owner,
        VaultLogic.BeginRedeemResult memory begun,
        address receiver,
        address caller,
        uint256 shares,
        bool feesEnabled,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 totalQueuedAssets,
        uint256 ownerQueued,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 wiringQueuedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) external returns (VaultLogic.CompleteRedeemAfterBurnResult memory) {
        return VaultLogic.completeRedeemAfterBurn(
            owner,
            begun.gross,
            begun.toReceiver,
            begun.split,
            feesEnabled,
            factory,
            feeRecipient,
            epochController,
            receiver,
            caller,
            shares,
            totalFeesPaid,
            userDepositsPool,
            totalQueuedAssets,
            ownerQueued,
            activatedStakePool,
            gv3ActivatedStake,
            wiringQueuedStake,
            globalReporting,
            lastReportedActivatedStake,
            VaultLogic.effectiveCheckpointEpoch(epochController),
            begun.rewardsReserve,
            begun.stream.streamLocked,
            begun.stream.streamEnd,
            begun.stream.streamLastCrystallized,
            queuedAssets_,
            stakeCheckpoints
        );
    }

    function beginRedeemFlow(
        address owner,
        uint256 shares,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps,
        uint256 depositEpochId,
        uint256 rewardsReserve,
        uint256 userDepositsPool,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        uint256 activatedStakePool,
        uint256 totalQueuedInAllSleeves,
        IEpochController epochController
    ) external returns (VaultLogic.BeginRedeemResult memory) {
        return VaultLogic.beginRedeem(
            owner,
            shares,
            feesEnabled,
            factory,
            exitVaultBps,
            depositEpochId,
            rewardsReserve,
            userDepositsPool,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            activatedStakePool,
            totalQueuedInAllSleeves,
            epochController
        );
    }

    function scheduleOwnerFeeFlow(
        uint8 kind,
        uint16 newBps,
        address factory,
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntryManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingInjectionManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingManagementManagerBps,
        IEpochController epochController
    ) external {
        VaultLogic.scheduleOwnerFeeIncrease(
            kind,
            newBps,
            factory,
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            pendingEntryManagerBps,
            pendingInjectionManagerBps,
            pendingManagementManagerBps,
            epochController
        );
    }

    function setOwnerFeeDecreaseFlow(
        uint8 kind,
        uint16 newBps,
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        uint16 exitVaultBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntryManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingInjectionManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingManagementManagerBps
    ) external returns (VaultLogic.SetOwnerFeeDecreaseResult memory) {
        return VaultLogic.setOwnerFeeDecrease(
            kind,
            newBps,
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            exitVaultBps,
            pendingEntryManagerBps,
            pendingInjectionManagerBps,
            pendingManagementManagerBps
        );
    }

    function applyPendingOwnerFeesFlow(
        uint16 entryManagerBps,
        uint16 injectionManagerBps,
        uint16 managementManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingEntryManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingInjectionManagerBps,
        VaultStorageTypes.PendingOwnerFee storage pendingManagementManagerBps,
        IEpochController epochController
    ) external returns (VaultLogic.ApplyPendingOwnerFeesResult memory) {
        return VaultLogic.applyPendingOwnerFees(
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            pendingEntryManagerBps,
            pendingInjectionManagerBps,
            pendingManagementManagerBps,
            epochController
        );
    }

    uint256 internal constant ALLOCATION_BPS_DENOM = 10_000;

    error Sleeve__InvalidAllocation();
    error Sleeve__AllocationSumMismatch();

    function enabledSleeveAllocationSum(
        bytes32[] storage sleeveIdList,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => uint16) storage sleeveAllocationBps
    ) external view returns (uint256 sum) {
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            if (universeSleeves[wiringId].enabled) {
                sum += sleeveAllocationBps[wiringId];
            }
        }
    }

    function splitSleeveAllocationAmount(
        uint256 amount,
        bytes32[] storage sleeveIdList,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => uint16) storage sleeveAllocationBps
    ) external view returns (bytes32[] memory wiringIds, uint256[] memory amounts) {
        uint256 len = sleeveIdList.length;
        uint256 count = 0;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            if (universeSleeves[wiringId].enabled && sleeveAllocationBps[wiringId] > 0) {
                count++;
            }
        }
        if (count == 0) {
            return (new bytes32[](0), new uint256[](0));
        }

        wiringIds = new bytes32[](count);
        amounts = new uint256[](count);
        uint256 idx = 0;
        bytes32 lastWiringId = bytes32(0);
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            if (!universeSleeves[wiringId].enabled || sleeveAllocationBps[wiringId] == 0) {
                continue;
            }
            wiringIds[idx] = wiringId;
            lastWiringId = wiringId;
            idx++;
        }

        uint256 allocated = 0;
        for (uint256 i = 0; i < count; i++) {
            if (wiringIds[i] == lastWiringId) {
                amounts[i] = amount - allocated;
            } else {
                amounts[i] = (amount * sleeveAllocationBps[wiringIds[i]]) / ALLOCATION_BPS_DENOM;
                allocated += amounts[i];
            }
        }
    }

    function storeSleeveAllocations(
        bytes32[] calldata wiringIds,
        uint16[] calldata bps,
        bytes32[] storage sleeveIdList,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        mapping(bytes32 => uint16) storage sleeveAllocationBps
    ) external {
        if (wiringIds.length != bps.length) {
            revert Sleeve__InvalidAllocation();
        }

        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            sleeveAllocationBps[sleeveIdList[i]] = 0;
        }

        uint256 sum = 0;
        for (uint256 i = 0; i < wiringIds.length; i++) {
            bytes32 wiringId = wiringIds[i];
            if (!universeSleeves[wiringId].enabled) {
                revert Sleeve__SleeveDisabled();
            }
            sleeveAllocationBps[wiringId] = bps[i];
            sum += bps[i];
        }

        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            if (universeSleeves[wiringId].enabled && sleeveAllocationBps[wiringId] == 0) {
                revert Sleeve__InvalidAllocation();
            }
        }

        if (sum != ALLOCATION_BPS_DENOM) {
            revert Sleeve__AllocationSumMismatch();
        }
    }

    function anyMaturedUnsettledQueue(
        bytes32[] storage sleeveIdList,
        bytes32 defaultWiringId,
        mapping(bytes32 => VaultStorageTypes.UniverseSleeve) storage universeSleeves,
        uint256 totalQueuedAssets,
        mapping(bytes32 => uint256) storage sleeveTotalQueued,
        uint256 queuedActivationEpoch,
        mapping(bytes32 => uint256) storage sleeveQueuedActivationEpoch
    ) external view returns (bool) {
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            uint256 queued = wiringId == defaultWiringId ? totalQueuedAssets : sleeveTotalQueued[wiringId];
            if (queued == 0) {
                continue;
            }
            IEpochController ctrl = IEpochController(universeSleeves[wiringId].epochController);
            uint256 qEpoch = wiringId == defaultWiringId ? queuedActivationEpoch : sleeveQueuedActivationEpoch[wiringId];
            uint256 currentEpochId = ctrl.currentEpochId();
            uint256 nextActivationEpoch = currentEpochId == 0 ? 1 : currentEpochId + 1;
            if (qEpoch > 0 && nextActivationEpoch > qEpoch) {
                return true;
            }
        }
        return false;
    }
}
