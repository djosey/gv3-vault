// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/Strings.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "../interfaces/IVaultFactory.sol";
import "../interfaces/IVaultWiring.sol";
import "../interfaces/IEpochController.sol";
import "./FeeSplitLib.sol";
import "./VaultFeeLogic.sol";
import "./VaultStorageTypes.sol";

interface IVaultERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

interface IVault4626 {
    function asset() external view returns (address);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function totalAssets() external view returns (uint256);
}

interface IVaultActivation {
    function settleQueuedActivation() external;
}

/**
 * @dev External library invoked via delegatecall from Vault. `address(this)` is the vault.
 *      Scalar vault slots are passed by value and returned when mutated; mappings and
 *      arrays use storage refs (supported in external library delegatecall).
 */
library VaultLogic {
    using SafeERC20 for IERC20;

    uint8 public constant FEE_KIND_ENTRY = 0;
    uint8 public constant FEE_KIND_EXIT = 1;
    uint8 public constant FEE_KIND_INJECTION = 2;
    uint8 public constant FEE_KIND_MANAGEMENT = 3;

    event StakeCheckpointRecorded(uint256 indexed epoch, uint256 stake);
    event RewardsStreamScheduled(uint256 indexed epochId, uint256 amount, uint256 streamLocked, uint256 unlockEnd);
    event RewardsCrystallized(uint256 amount, uint256 streamLockedRemaining, uint256 unlockEnd);
    event DepositQueuedV2(address indexed user, uint256 assets, uint256 queuedAssets);
    event DepositActivatedV2(address indexed user, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares);
    event ReserveIncreased(uint256 indexed epochId, uint256 amountNet);
    event WithdrawalQueuedV2(address indexed user, uint256 amount);
    event ActivatedStakeReturnedToDeposits(uint256 amount);
    event ActivatedStakeMoved(bytes32 indexed fromWiring, bytes32 indexed toWiring, uint256 amount);
    event WiringRegistered(bytes32 indexed wiringId, address adapter);
    event WiringEnabledUpdated(bytes32 indexed wiringId, bool enabled);
    event ReserveWithdrawn(uint256 indexed epochId, address indexed to, uint256 amount);

    struct PayoutFeeResult {
        uint256 totalFeesPaid;
        uint256 userDepositsPool;
    }

    struct StreamSnapshot {
        uint256 streamLocked;
        uint256 streamEnd;
        uint256 streamLastCrystallized;
    }

    struct CrystallizeResult {
        uint256 rewardsReserve;
        uint256 userDepositsPool;
        StreamSnapshot stream;
    }

    struct RefreshBucketsResult {
        uint256 rewardsReserve;
        uint256 userDepositsPool;
        StreamSnapshot stream;
    }

    function refreshBuckets(
        address asset,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedInAllSleeves,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) external returns (RefreshBucketsResult memory result) {
        CrystallizeResult memory c = _crystallizeStream(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            rewardsReserve,
            userDepositsPool
        );
        result.rewardsReserve = c.rewardsReserve;
        result.userDepositsPool = _syncUnexpectedBalance(
            asset,
            c.userDepositsPool,
            activatedStakePool,
            totalQueuedInAllSleeves,
            c.rewardsReserve
        );
        result.stream = c.stream;
    }

    function previewDepositShares(
        uint256 assets,
        bool feesEnabled,
        address factory,
        uint16 effectiveEntryManagerBps
    ) external view returns (uint256) {
        return VaultFeeLogic.previewDepositShares(assets, feesEnabled, factory, effectiveEntryManagerBps);
    }

    function previewRedeemAssets(
        uint256 shares,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps
    ) external view returns (uint256) {
        return VaultFeeLogic.previewRedeemAssets(shares, feesEnabled, factory, exitVaultBps);
    }

    function previewWithdrawShares(
        uint256 assets,
        bool feesEnabled,
        address factory,
        uint16 exitVaultBps
    ) external view returns (uint256) {
        return VaultFeeLogic.previewWithdrawShares(assets, feesEnabled, factory, exitVaultBps);
    }

    function effectiveOwnerBps(
        VaultStorageTypes.PendingOwnerFee storage pending,
        uint16 active,
        IEpochController epochController
    ) external view returns (uint16) {
        return VaultFeeLogic.effectiveOwnerBps(pending, active, epochController);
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
    ) external returns (VaultFeeLogic.ScheduleOwnerFeeResult memory result) {
        return VaultFeeLogic.scheduleOwnerFeeIncrease(
            kind,
            newBps,
            factory,
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            pendingEntry,
            pendingInjection,
            pendingManagement,
            epochController
        );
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
        VaultFeeLogic.SetOwnerFeeDecreaseResult memory feeResult = VaultFeeLogic.setOwnerFeeDecrease(
            kind,
            newBps,
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            exitVaultBps,
            pendingEntry,
            pendingInjection,
            pendingManagement
        );
        result.entryManagerBps = feeResult.entryManagerBps;
        result.injectionManagerBps = feeResult.injectionManagerBps;
        result.managementManagerBps = feeResult.managementManagerBps;
        result.exitVaultBps = feeResult.exitVaultBps;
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
        VaultFeeLogic.ApplyPendingOwnerFeesResult memory feeResult = VaultFeeLogic.applyPendingOwnerFees(
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            pendingEntry,
            pendingInjection,
            pendingManagement,
            epochController
        );
        result.entryManagerBps = feeResult.entryManagerBps;
        result.injectionManagerBps = feeResult.injectionManagerBps;
        result.managementManagerBps = feeResult.managementManagerBps;
    }

    function deductFromPools(uint256 amount, uint256 userDepositsPool) external pure returns (uint256 remaining, uint256 newUserDepositsPool) {
        return _deductFromPools(amount, userDepositsPool);
    }

    function vestedPending(
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        uint256 totalSupply_
    ) external view returns (uint256) {
        return _vestedPending(streamLocked, streamEnd, streamLastCrystallized, totalSupply_);
    }

    function crystallizeStream(
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        uint256 rewardsReserve,
        uint256 userDepositsPool
    ) external returns (CrystallizeResult memory result) {
        return _crystallizeStream(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            rewardsReserve,
            userDepositsPool
        );
    }

    function scheduleStream(
        uint256 epochId,
        uint256 netAmount,
        uint256 rewardUnlockDuration,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) external returns (StreamSnapshot memory stream) {
        return _scheduleStream(
            epochId,
            netAmount,
            rewardUnlockDuration,
            streamLocked,
            streamEnd,
            streamLastCrystallized
        );
    }

    function computeTotalAssets(
        address asset,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) external view returns (uint256) {
        return _computeTotalAssets(asset, rewardsReserve, streamLocked, streamEnd, streamLastCrystallized);
    }

    function verifyAccountingInvariant(
        address asset,
        uint256 rewardsReserve,
        uint256 totalAssets_
    ) external view {
        _verifyAccountingInvariant(asset, rewardsReserve, totalAssets_);
    }

    function syncUnexpectedBalance(
        address asset,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedInAllSleeves,
        uint256 rewardsReserve
    ) external view returns (uint256) {
        return _syncUnexpectedBalance(asset, userDepositsPool, activatedStakePool, totalQueuedInAllSleeves, rewardsReserve);
    }

    function effectiveCheckpointEpoch(IEpochController epochController) external view returns (uint256) {
        return _effectiveCheckpointEpoch(epochController);
    }

    function recordStakeCheckpoint(
        uint256 effectiveEpoch,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 gv3ActivatedStake
    ) external returns (uint256 newLastReportedActivatedStake) {
        return _recordStakeCheckpoint(
            effectiveEpoch,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake,
            gv3ActivatedStake
        );
    }

    function increaseQueuedStake(
        uint256 amount,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake
    ) external pure returns (uint256 newTotalQueuedAssets, uint256 newWiringQueuedStake) {
        return _increaseQueuedStake(amount, totalQueuedAssets, wiringQueuedStake);
    }

    function decreaseQueuedStake(
        uint256 amount,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake
    ) external pure returns (uint256 newTotalQueuedAssets, uint256 newWiringQueuedStake) {
        return _decreaseQueuedStake(amount, totalQueuedAssets, wiringQueuedStake);
    }

    struct ActivatedStakeMutation {
        uint256 activatedStakePool;
        uint256 gv3ActivatedStake;
        uint256 lastReportedActivatedStake;
    }

    struct AccrueManagementFeeParams {
        uint256 epochId;
        uint256 base;
        address factory;
        uint16 effectiveManagementManagerBps;
        address feeRecipient;
        uint256 totalFeesPaid;
        uint256 userDepositsPool;
        uint256 activatedStakePool;
        uint256 gv3ActivatedStake;
        bool globalReporting;
        uint256 lastReportedActivatedStake;
        uint256 rewardsReserve;
        uint256 streamLocked;
        uint256 streamEnd;
        uint256 streamLastCrystallized;
    }

    struct QueueExistingDepositParams {
        address user;
        uint256 assets;
        uint256 userOwnedAssets;
        uint256 currentQueued;
        bool depositsPaused;
        uint256 minDeposit;
        uint256 userDepositsPool;
        uint256 activatedStakePool;
        uint256 totalQueuedAssets;
        uint256 wiringQueuedStake;
        uint256 gv3ActivatedStake;
        uint256 queuedActivationEpoch;
        bool globalReporting;
        uint256 lastReportedActivatedStake;
        uint256 rewardsReserve;
        uint256 streamLocked;
        uint256 streamEnd;
        uint256 streamLastCrystallized;
    }

    struct QueueExistingDepositResult {
        uint256 userDepositsPool;
        uint256 activatedStakePool;
        uint256 totalQueuedAssets;
        uint256 wiringQueuedStake;
        uint256 gv3ActivatedStake;
        uint256 queuedActivationEpoch;
        uint256 lastReportedActivatedStake;
    }

    struct ProcessInjectionParams {
        uint256 epochId;
        uint256 amount;
        bool feesEnabled;
        address factory;
        uint16 effectiveInjectionManagerBps;
        address feeRecipient;
        uint256 totalFeesPaid;
        uint256 userDepositsPool;
        uint256 rewardsReserve;
        uint256 rewardUnlockDuration;
        uint256 streamLocked;
        uint256 streamEnd;
        uint256 streamLastCrystallized;
    }

    struct ProcessInjectionResult {
        PayoutFeeResult feeResult;
        uint256 rewardsReserve;
        StreamSnapshot stream;
    }

    function increaseActivatedStake(
        uint256 amount,
        uint256 checkpointEpoch,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake
    ) external returns (ActivatedStakeMutation memory result) {
        return _increaseActivatedStake(
            amount,
            checkpointEpoch,
            activatedStakePool,
            gv3ActivatedStake,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake
        );
    }

    function decreaseActivatedStake(
        uint256 amount,
        uint256 checkpointEpoch,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake
    ) external returns (ActivatedStakeMutation memory result) {
        return _decreaseActivatedStake(
            amount,
            checkpointEpoch,
            activatedStakePool,
            gv3ActivatedStake,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake
        );
    }

    function stakeAtEpochClose(
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        uint256 epochId
    ) external view returns (uint256) {
        return _stakeAtEpochClose(stakeCheckpoints, epochId);
    }

    function queueExistingDeposit(
        QueueExistingDepositParams memory params,
        IEpochController epochController,
        mapping(address => uint256) storage queuedAssets_,
        mapping(address => uint256) storage userQueueForEpoch,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) external returns (QueueExistingDepositResult memory result) {
        return _queueExistingDepositBody(params, epochController, queuedAssets_, userQueueForEpoch, stakeCheckpoints);
    }

    function queueExistingDepositDirect(
        address user,
        uint256 assets,
        bool depositsPaused,
        uint256 minDeposit,
        uint256 lastActivatedEpochId,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake,
        uint256 gv3ActivatedStake,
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
    ) external returns (QueueExistingDepositResult memory result) {
        QueueExistingDepositParams memory params = QueueExistingDepositParams({
            user: user,
            assets: assets,
            userOwnedAssets: IVault4626(address(this)).convertToAssets(IVaultERC20(address(this)).balanceOf(user)),
            currentQueued: _rawQueuedAssets(queuedAssets_, userQueueForEpoch, user, lastActivatedEpochId),
            depositsPaused: depositsPaused,
            minDeposit: minDeposit,
            userDepositsPool: userDepositsPool,
            activatedStakePool: activatedStakePool,
            totalQueuedAssets: totalQueuedAssets,
            wiringQueuedStake: wiringQueuedStake,
            gv3ActivatedStake: gv3ActivatedStake,
            queuedActivationEpoch: queuedActivationEpoch,
            globalReporting: globalReporting,
            lastReportedActivatedStake: lastReportedActivatedStake,
            rewardsReserve: rewardsReserve,
            streamLocked: streamLocked,
            streamEnd: streamEnd,
            streamLastCrystallized: streamLastCrystallized
        });
        return _queueExistingDepositBody(params, epochController, queuedAssets_, userQueueForEpoch, stakeCheckpoints);
    }

    struct DepositCoreResult {
        uint256 netAssets;
        uint256 netShares;
        uint256 totalFeesPaid;
        uint256 userDepositsPool;
        uint256 rewardsReserve;
        StreamSnapshot stream;
    }

    function _queueExistingDepositBody(
        QueueExistingDepositParams memory params,
        IEpochController epochController,
        mapping(address => uint256) storage queuedAssets_,
        mapping(address => uint256) storage userQueueForEpoch,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) internal returns (QueueExistingDepositResult memory result) {
        require(params.assets > 0, "Vault: zero amount");
        require(!params.depositsPaused, "Vault: paused");
        require(params.assets <= params.userDepositsPool, "Vault: insufficient assets in pool");
        // Vault operator queues from the shared idle pool; per-shareholder caps are not used.
        require(
            params.user == OwnableUpgradeable(address(this)).owner(),
            "Vault: only vault owner may queue"
        );

        result.userDepositsPool = params.userDepositsPool;
        result.activatedStakePool = params.activatedStakePool;
        result.totalQueuedAssets = params.totalQueuedAssets;
        result.wiringQueuedStake = params.wiringQueuedStake;
        result.gv3ActivatedStake = params.gv3ActivatedStake;
        result.queuedActivationEpoch = params.queuedActivationEpoch;
        result.lastReportedActivatedStake = params.lastReportedActivatedStake;

        uint256 currentEpochId = epochController.currentEpochId();
        bool isCurrentEpochClosed = false;
        if (currentEpochId > 0) {
            bool isActive = epochController.isEpochActive(currentEpochId);
            bool isClosed = epochController.isEpochClosed(currentEpochId);
            isCurrentEpochClosed = isClosed;
            require(isActive || isClosed, "Vault: bad epoch");
        }

        address asset = IVault4626(address(this)).asset();

        result.userDepositsPool -= params.assets;

        if (isCurrentEpochClosed) {
            ActivatedStakeMutation memory stakeResult = _increaseActivatedStake(
                params.assets,
                _effectiveCheckpointEpoch(epochController),
                result.activatedStakePool,
                result.gv3ActivatedStake,
                stakeCheckpoints,
                epochController,
                params.globalReporting,
                result.lastReportedActivatedStake
            );
            result.activatedStakePool = stakeResult.activatedStakePool;
            result.gv3ActivatedStake = stakeResult.gv3ActivatedStake;
            result.lastReportedActivatedStake = stakeResult.lastReportedActivatedStake;
            emit DepositActivatedV2(params.user, params.assets, 0);
        } else {
            require(
                result.totalQueuedAssets == 0 || _getNextActivationEpochId(currentEpochId) <= result.queuedActivationEpoch,
                "Vault: settle matured queue first"
            );

            if (result.totalQueuedAssets == 0) {
                uint256 pinned = _getNextActivationEpochId(currentEpochId);
                if (epochController.isRegistered(address(this))) {
                    uint256 registrationFloor = epochController.vaultRegistrationEpoch(address(this)) + 1;
                    if (registrationFloor > pinned) {
                        pinned = registrationFloor;
                    }
                }
                result.queuedActivationEpoch = pinned;
                _registerPendingActivation(epochController, pinned);
            }

            (result.totalQueuedAssets, result.wiringQueuedStake) = _increaseQueuedStake(
                params.assets,
                result.totalQueuedAssets,
                result.wiringQueuedStake
            );
            emit DepositQueuedV2(params.user, params.assets, result.totalQueuedAssets);
        }

        uint256 totalAssetsAfter = _computeTotalAssets(
            asset,
            params.rewardsReserve,
            params.streamLocked,
            params.streamEnd,
            params.streamLastCrystallized
        );
        _verifyAccountingInvariant(asset, params.rewardsReserve, totalAssetsAfter);
    }

    function depositCore(
        address caller,
        address receiver,
        uint256 assets,
        uint256 shares,
        bool depositsPaused,
        uint256 minDeposit,
        bool depositsEnabled,
        bool feesEnabled,
        address factory,
        uint16 effectiveEntryManagerBps,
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
    ) external returns (DepositCoreResult memory result) {
        if (depositsPaused) revert("Vault: paused");
        if (!depositsEnabled) revert("Vault: not approved");
        if (assets == 0) revert("Vault: zero amount");
        if (receiver == address(0)) revert("Vault: invalid receiver");

        CrystallizeResult memory c = _crystallizeStream(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            rewardsReserve,
            userDepositsPool
        );
        result.rewardsReserve = c.rewardsReserve;
        result.userDepositsPool = c.userDepositsPool;
        result.stream = c.stream;

        address token = IVault4626(address(this)).asset();
        result.userDepositsPool = _syncUnexpectedBalance(
            token,
            result.userDepositsPool,
            activatedStakePool,
            totalQueuedInAllSleeves,
            result.rewardsReserve
        );
        _verifyAccountingInvariant(
            token,
            result.rewardsReserve,
            _computeTotalAssets(token, result.rewardsReserve, result.stream.streamLocked, result.stream.streamEnd, result.stream.streamLastCrystallized)
        );

        IERC20(token).safeTransferFrom(caller, address(this), assets);

        PayoutFeeResult memory feeResult;
        feeResult.totalFeesPaid = totalFeesPaid;
        feeResult.userDepositsPool = result.userDepositsPool;
        if (!feesEnabled) {
            result.netAssets = assets;
        } else {
            IVaultFactory factoryRef = IVaultFactory(factory);
            FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
                assets,
                factoryRef.effectiveEntryBurnBps(),
                factoryRef.effectiveEntryDaoBps(),
                effectiveEntryManagerBps,
                0
            );
            require(split.net > 0, "Vault: fee exceeds deposit");
            VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.payoutFeeSplit(
                FEE_KIND_ENTRY,
                assets,
                split,
                factory,
                feeRecipient,
                epochController,
                totalFeesPaid,
                result.userDepositsPool
            );
            feeResult.totalFeesPaid = paid.totalFeesPaid;
            feeResult.userDepositsPool = paid.userDepositsPool;
            result.netAssets = split.net;
        }
        result.totalFeesPaid = feeResult.totalFeesPaid;
        result.userDepositsPool = feeResult.userDepositsPool;
        result.netShares = (feesEnabled && result.netAssets != assets)
            ? IVault4626(address(this)).convertToShares(result.netAssets)
            : shares;
        result.userDepositsPool += result.netAssets;
        _verifyAccountingInvariant(
            token,
            result.rewardsReserve,
            _computeTotalAssets(token, result.rewardsReserve, result.stream.streamLocked, result.stream.streamEnd, result.stream.streamLastCrystallized)
        );
    }

    struct BeginRedeemResult {
        uint256 gross;
        uint256 toReceiver;
        FeeSplitLib.Split split;
        uint256 rewardsReserve;
        uint256 userDepositsPool;
        StreamSnapshot stream;
    }

    function beginRedeem(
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
    ) external returns (BeginRedeemResult memory result) {
        return _beginRedeem(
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

    function _beginRedeem(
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
    ) internal returns (BeginRedeemResult memory result) {
        if (depositEpochId > 0 && address(epochController) != address(0)) {
            require(epochController.isEpochClosed(depositEpochId), "Vault: withdrawal locked until next epoch");
        }

        uint256 supply = IVaultERC20(address(this)).totalSupply();
        if (rewardsReserve > 0 || streamLocked > 0) {
            require(supply > shares, "Vault: minimum liquidity");
        }

        CrystallizeResult memory c = _crystallizeStream(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            rewardsReserve,
            userDepositsPool
        );
        result.rewardsReserve = c.rewardsReserve;
        result.userDepositsPool = c.userDepositsPool;
        result.stream = c.stream;

        address token = IVault4626(address(this)).asset();
        result.userDepositsPool = _syncUnexpectedBalance(token, result.userDepositsPool, activatedStakePool, totalQueuedInAllSleeves, result.rewardsReserve);
        _verifyAccountingInvariant(
            token,
            result.rewardsReserve,
            _computeTotalAssets(token, result.rewardsReserve, result.stream.streamLocked, result.stream.streamEnd, result.stream.streamLastCrystallized)
        );

        result.gross = IVault4626(address(this)).convertToAssets(shares);
        (result.toReceiver, result.split) = VaultFeeLogic.exitFeeNet(result.gross, feesEnabled, factory, exitVaultBps);
    }

    function processInjectionRewards(
        ProcessInjectionParams memory params,
        IEpochController epochController
    ) external returns (ProcessInjectionResult memory result) {
        return _processInjectionRewards(params, epochController);
    }

    function _processInjectionRewards(
        ProcessInjectionParams memory params,
        IEpochController epochController
    ) internal returns (ProcessInjectionResult memory result) {
        IVaultFactory factoryRef = IVaultFactory(params.factory);
        FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
            params.amount,
            params.feesEnabled ? factoryRef.effectiveInjectionBurnBps() : 0,
            params.feesEnabled ? factoryRef.effectiveInjectionDaoBps() : 0,
            params.feesEnabled ? params.effectiveInjectionManagerBps : 0,
            0
        );
        result.feeResult.totalFeesPaid = params.totalFeesPaid;
        result.feeResult.userDepositsPool = params.userDepositsPool;
        if (params.feesEnabled) {
            VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.payoutFeeSplit(
                FEE_KIND_INJECTION,
                params.amount,
                split,
                params.factory,
                params.feeRecipient,
                epochController,
                params.totalFeesPaid,
                params.userDepositsPool
            );
            result.feeResult.totalFeesPaid = paid.totalFeesPaid;
            result.feeResult.userDepositsPool = paid.userDepositsPool;
        } else {
            split.net = params.amount;
        }

        result.rewardsReserve = params.rewardsReserve + split.net;
        result.stream = _scheduleStream(
            params.epochId,
            split.net,
            params.rewardUnlockDuration,
            params.streamLocked,
            params.streamEnd,
            params.streamLastCrystallized
        );
        emit ReserveIncreased(params.epochId, split.net);
    }

    function accrueManagementFeeCore(
        AccrueManagementFeeParams memory params,
        IEpochController epochController,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    )
        external
        returns (
            uint256 newLastManagementFeeEpoch,
            PayoutFeeResult memory feeResult,
            uint256 newUserDepositsPool,
            ActivatedStakeMutation memory stakeResult
        )
    {
        return _accrueManagementFeeCore(params, epochController, stakeCheckpoints);
    }

    function _accrueManagementFeeCore(
        AccrueManagementFeeParams memory params,
        IEpochController epochController,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    )
        internal
        returns (
            uint256 newLastManagementFeeEpoch,
            PayoutFeeResult memory feeResult,
            uint256 newUserDepositsPool,
            ActivatedStakeMutation memory stakeResult
        )
    {
        newLastManagementFeeEpoch = params.epochId;
        feeResult.totalFeesPaid = params.totalFeesPaid;
        feeResult.userDepositsPool = params.userDepositsPool;
        newUserDepositsPool = params.userDepositsPool;
        stakeResult.activatedStakePool = params.activatedStakePool;
        stakeResult.gv3ActivatedStake = params.gv3ActivatedStake;
        stakeResult.lastReportedActivatedStake = params.lastReportedActivatedStake;

        if (params.base == 0) {
            return (newLastManagementFeeEpoch, feeResult, newUserDepositsPool, stakeResult);
        }

        IVaultFactory factoryRef = IVaultFactory(params.factory);
        FeeSplitLib.Split memory split = FeeSplitLib.computeFourLeg(
            params.base,
            factoryRef.effectiveManagementBurnBps(),
            factoryRef.effectiveManagementDaoBps(),
            params.effectiveManagementManagerBps,
            0
        );
        uint256 totalFee = split.burn + split.dao + split.manager;
        if (totalFee == 0) {
            return (newLastManagementFeeEpoch, feeResult, newUserDepositsPool, stakeResult);
        }

        uint256 remaining;
        (remaining, newUserDepositsPool) = _deductFromPools(totalFee, newUserDepositsPool);
        if (remaining > 0) {
            require(stakeResult.activatedStakePool >= remaining, "Vault: insufficient for fee");
            stakeResult = _decreaseActivatedStake(
                remaining,
                _effectiveCheckpointEpoch(epochController),
                stakeResult.activatedStakePool,
                stakeResult.gv3ActivatedStake,
                stakeCheckpoints,
                epochController,
                params.globalReporting,
                stakeResult.lastReportedActivatedStake
            );
        }

        VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.payoutFeeSplit(
            FEE_KIND_MANAGEMENT,
            params.base,
            split,
            params.factory,
            params.feeRecipient,
            epochController,
            feeResult.totalFeesPaid,
            newUserDepositsPool
        );
        feeResult.totalFeesPaid = paid.totalFeesPaid;
        feeResult.userDepositsPool = paid.userDepositsPool;
        newUserDepositsPool = feeResult.userDepositsPool;

        address asset = IVault4626(address(this)).asset();
        uint256 totalAssets_ = _computeTotalAssets(
            asset,
            params.rewardsReserve,
            params.streamLocked,
            params.streamEnd,
            params.streamLastCrystallized
        );
        _verifyAccountingInvariant(asset, params.rewardsReserve, totalAssets_);
    }

    struct MoveActivatedStakeParams {
        bytes32 fromWiring;
        bytes32 toWiring;
        uint256 amount;
        bytes32 defaultWiringId;
        uint256 gv3ActivatedStake;
        bool globalReporting;
        uint256 lastReportedActivatedStake;
    }

    function moveActivatedStake(
        MoveActivatedStakeParams memory params,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled,
        mapping(bytes32 => uint256) storage wiringActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (uint256 newLastReportedActivatedStake) {
        require(params.fromWiring != params.toWiring, "Vault: same wiring");
        require(params.amount > 0, "Vault: zero amount");
        require(wirings[params.fromWiring] != address(0) && wirings[params.toWiring] != address(0), "Vault: unknown wiring");
        require(wiringEnabled[params.fromWiring] && wiringEnabled[params.toWiring], "Vault: wiring disabled");
        require(wiringActivatedStake[params.fromWiring] >= params.amount, "Vault: insufficient wiring stake");

        uint256 eff = _effectiveCheckpointEpoch(epochController);
        IVaultWiring(wirings[params.fromWiring]).onStakeLeft(address(this), params.amount, eff);
        wiringActivatedStake[params.fromWiring] -= params.amount;
        wiringActivatedStake[params.toWiring] += params.amount;
        IVaultWiring(wirings[params.toWiring]).onStakeJoined(address(this), params.amount, eff);

        newLastReportedActivatedStake = params.lastReportedActivatedStake;
        if (params.fromWiring == params.defaultWiringId || params.toWiring == params.defaultWiringId) {
            newLastReportedActivatedStake = _syncGv3GlobalReporting(
                eff,
                params.globalReporting,
                wiringActivatedStake[params.defaultWiringId],
                params.lastReportedActivatedStake,
                stakeCheckpoints,
                epochController
            );
        }
        emit ActivatedStakeMoved(params.fromWiring, params.toWiring, params.amount);
    }

    struct SettleQueuedActivationResult {
        uint256 totalQueuedAssets;
        uint256 wiringQueuedStake;
        uint256 activatedStakePool;
        uint256 gv3ActivatedStake;
        uint256 lastReportedActivatedStake;
        uint256 lastActivatedEpochId;
    }

    function settleQueuedActivation(
        uint256 globalTotalQueuedAssets,
        uint256 wiringQueuedStake,
        uint256 activateAmount,
        uint256 queuedActivationEpoch,
        uint256 lastActivatedEpochId,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (SettleQueuedActivationResult memory result) {
        if (activateAmount == 0) {
            result.totalQueuedAssets = globalTotalQueuedAssets;
            result.wiringQueuedStake = wiringQueuedStake;
            result.activatedStakePool = activatedStakePool;
            result.gv3ActivatedStake = gv3ActivatedStake;
            result.lastReportedActivatedStake = lastReportedActivatedStake;
            result.lastActivatedEpochId = lastActivatedEpochId;
            return result;
        }
        require(
            activateAmount <= wiringQueuedStake && activateAmount <= globalTotalQueuedAssets,
            "Vault: bad partial settle"
        );
        require(
            queuedActivationEpoch > 0 && epochController.isEpochClosed(queuedActivationEpoch - 1),
            "Vault: queue not matured"
        );

        result.totalQueuedAssets = globalTotalQueuedAssets - activateAmount;
        result.wiringQueuedStake = wiringQueuedStake - activateAmount;
        ActivatedStakeMutation memory stakeResult = _increaseActivatedStake(
            activateAmount,
            queuedActivationEpoch,
            activatedStakePool,
            gv3ActivatedStake,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake
        );
        result.activatedStakePool = stakeResult.activatedStakePool;
        result.gv3ActivatedStake = stakeResult.gv3ActivatedStake;
        result.lastReportedActivatedStake = stakeResult.lastReportedActivatedStake;
        result.lastActivatedEpochId = queuedActivationEpoch > lastActivatedEpochId ? queuedActivationEpoch : lastActivatedEpochId;
        emit DepositActivatedV2(address(0), activateAmount, 0);
    }

    struct WithdrawActivatedStakeResult {
        uint256 activatedStakePool;
        uint256 gv3ActivatedStake;
        uint256 lastReportedActivatedStake;
        uint256 userDepositsPool;
    }

    function withdrawActivatedStakeCore(
        uint256 amount,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 userDepositsPool,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (WithdrawActivatedStakeResult memory result) {
        require(amount > 0, "Vault: amount must be > 0");
        require(amount <= activatedStakePool, "Vault: insufficient activated stake");

        ActivatedStakeMutation memory stakeResult = _decreaseActivatedStake(
            amount,
            _effectiveCheckpointEpoch(epochController),
            activatedStakePool,
            gv3ActivatedStake,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake
        );
        result.activatedStakePool = stakeResult.activatedStakePool;
        result.gv3ActivatedStake = stakeResult.gv3ActivatedStake;
        result.lastReportedActivatedStake = stakeResult.lastReportedActivatedStake;
        result.userDepositsPool = userDepositsPool + amount;
        emit ActivatedStakeReturnedToDeposits(amount);
    }

    function withdrawQueuedCore(
        uint256 assets,
        uint256 sleeveBucketQueued,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake
    ) external returns (uint256 newTotalQueuedAssets, uint256 newWiringQueuedStake) {
        require(sleeveBucketQueued >= assets, "Vault: insufficient queued balance");
        require(totalQueuedAssets > 0, "Vault: queued assets already activated automatically");

        (newTotalQueuedAssets, newWiringQueuedStake) = _decreaseQueuedStake(assets, totalQueuedAssets, wiringQueuedStake);
        emit WithdrawalQueuedV2(OwnableUpgradeable(address(this)).owner(), assets);
    }

    function adjustStreamForReserveWithdraw(
        uint256 amount,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) external view returns (StreamSnapshot memory stream) {
        stream = StreamSnapshot({
            streamLocked: streamLocked,
            streamEnd: streamEnd,
            streamLastCrystallized: streamLastCrystallized
        });
        if (stream.streamLocked > 0) {
            uint256 streamReduction = amount < stream.streamLocked ? amount : stream.streamLocked;
            stream.streamLocked -= streamReduction;
            if (stream.streamLocked == 0) {
                stream.streamEnd = block.timestamp;
                stream.streamLastCrystallized = block.timestamp;
            }
        }
    }

    struct JoinGlobalStakeResult {
        bool globalReporting;
        uint256 lastReportedActivatedStake;
        uint256 stake;
        uint256 effectiveEpoch;
    }

    function joinGlobalStakeAccounting(
        uint256 gv3ActivatedStake,
        IEpochController epochController
    ) external returns (JoinGlobalStakeResult memory result) {
        result.globalReporting = true;
        result.lastReportedActivatedStake = gv3ActivatedStake;
        result.stake = gv3ActivatedStake;
        result.effectiveEpoch = _effectiveCheckpointEpoch(epochController);
        if (epochController.isRegistered(address(this))) {
            uint256 registrationFloor = epochController.vaultRegistrationEpoch(address(this)) + 1;
            if (registrationFloor > result.effectiveEpoch) {
                result.effectiveEpoch = registrationFloor;
            }
        }
    }

    struct LeaveGlobalStakeResult {
        uint256 stake;
        uint256 effectiveEpoch;
        uint256 lastReportedActivatedStake;
        bool globalReporting;
    }

    function leaveGlobalStakeAccounting(
        uint256 lastReportedActivatedStake,
        IEpochController epochController
    ) external returns (LeaveGlobalStakeResult memory result) {
        result.stake = lastReportedActivatedStake;
        result.lastReportedActivatedStake = 0;
        result.globalReporting = false;
        result.effectiveEpoch = _effectiveCheckpointEpoch(epochController);
    }

    struct PullGrossFromPoolsParams {
        address owner;
        uint256 gross;
        uint256 userDepositsPool;
        uint256 totalQueuedAssets;
        uint256 ownerQueued;
        uint256 activatedStakePool;
        uint256 gv3ActivatedStake;
        uint256 wiringQueuedStake;
        bool globalReporting;
        uint256 lastReportedActivatedStake;
        uint256 checkpointEpoch;
    }

    struct PullGrossFromPoolsResult {
        uint256 userDepositsPool;
        uint256 totalQueuedAssets;
        uint256 ownerQueuedNew;
        uint256 wiringQueuedStake;
        ActivatedStakeMutation stakeMutation;
        bool deductedActivatedStake;
        uint256 activatedDeduction;
    }

    function pullGrossFromPools(
        PullGrossFromPoolsParams memory params,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (PullGrossFromPoolsResult memory result) {
        return _pullGrossFromPools(params, queuedAssets_, stakeCheckpoints, epochController);
    }

    function _pullGrossFromPools(
        PullGrossFromPoolsParams memory params,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) internal returns (PullGrossFromPoolsResult memory result) {
        result.userDepositsPool = params.userDepositsPool;
        result.totalQueuedAssets = params.totalQueuedAssets;
        result.wiringQueuedStake = params.wiringQueuedStake;
        result.ownerQueuedNew = params.ownerQueued;
        result.stakeMutation.activatedStakePool = params.activatedStakePool;
        result.stakeMutation.gv3ActivatedStake = params.gv3ActivatedStake;
        result.stakeMutation.lastReportedActivatedStake = params.lastReportedActivatedStake;

        uint256 remaining = params.gross;
        if (remaining > 0 && result.userDepositsPool > 0) {
            uint256 fromBucket1 = remaining > result.userDepositsPool ? result.userDepositsPool : remaining;
            result.userDepositsPool -= fromBucket1;
            remaining -= fromBucket1;
        }

        if (remaining > 0 && result.totalQueuedAssets > 0 && params.ownerQueued > 0) {
            uint256 fromBucket3 = remaining > params.ownerQueued ? params.ownerQueued : remaining;
            result.ownerQueuedNew = params.ownerQueued - fromBucket3;
            (result.totalQueuedAssets, result.wiringQueuedStake) = _decreaseQueuedStake(
                fromBucket3,
                result.totalQueuedAssets,
                result.wiringQueuedStake
            );
            remaining -= fromBucket3;
        }

        if (remaining > 0) {
            require(result.stakeMutation.activatedStakePool >= remaining, "Vault: insufficient assets");
            result.deductedActivatedStake = true;
            result.activatedDeduction = remaining;
            result.stakeMutation = _decreaseActivatedStake(
                remaining,
                params.checkpointEpoch,
                result.stakeMutation.activatedStakePool,
                result.stakeMutation.gv3ActivatedStake,
                stakeCheckpoints,
                epochController,
                params.globalReporting,
                result.stakeMutation.lastReportedActivatedStake
            );
        }
    }

    function finalizeRedeem(
        uint256 gross,
        uint256 toReceiver,
        FeeSplitLib.Split memory split,
        bool feesEnabled,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        address receiver,
        address caller,
        address owner,
        uint256 shares,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) external returns (PayoutFeeResult memory feeResult, uint256 newUserDepositsPool) {
        VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.chargeExitFees(
            gross,
            split,
            feesEnabled,
            factory,
            feeRecipient,
            epochController,
            totalFeesPaid,
            userDepositsPool
        );
        feeResult.totalFeesPaid = paid.totalFeesPaid;
        feeResult.userDepositsPool = paid.userDepositsPool;
        newUserDepositsPool = feeResult.userDepositsPool;
        IERC20(IVault4626(address(this)).asset()).safeTransfer(receiver, toReceiver);
        emit Withdraw(caller, receiver, owner, toReceiver, shares);

        address asset = IVault4626(address(this)).asset();
        uint256 totalAssets_ = _computeTotalAssets(asset, rewardsReserve, streamLocked, streamEnd, streamLastCrystallized);
        _verifyAccountingInvariant(asset, rewardsReserve, totalAssets_);
    }

    struct CompleteRedeemAfterBurnResult {
        PullGrossFromPoolsResult pull;
        PayoutFeeResult feeResult;
    }

    function completeRedeemAfterBurn(
        address owner,
        uint256 gross,
        uint256 toReceiver,
        FeeSplitLib.Split memory split,
        bool feesEnabled,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        address receiver,
        address caller,
        uint256 shares,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 totalQueuedAssets,
        uint256 ownerQueued,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 wiringQueuedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 checkpointEpoch,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) external returns (CompleteRedeemAfterBurnResult memory result) {
        return _completeRedeemAfterBurn(
            owner,
            gross,
            toReceiver,
            split,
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
            checkpointEpoch,
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            queuedAssets_,
            stakeCheckpoints
        );
    }

    function _completeRedeemAfterBurn(
        address owner,
        uint256 gross,
        uint256 toReceiver,
        FeeSplitLib.Split memory split,
        bool feesEnabled,
        address factory,
        address feeRecipient,
        IEpochController epochController,
        address receiver,
        address caller,
        uint256 shares,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 totalQueuedAssets,
        uint256 ownerQueued,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 wiringQueuedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 checkpointEpoch,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints
    ) internal returns (CompleteRedeemAfterBurnResult memory result) {
        result.pull = _pullGrossFromPools(
            PullGrossFromPoolsParams({
                owner: owner,
                gross: gross,
                userDepositsPool: userDepositsPool,
                totalQueuedAssets: totalQueuedAssets,
                ownerQueued: ownerQueued,
                activatedStakePool: activatedStakePool,
                gv3ActivatedStake: gv3ActivatedStake,
                wiringQueuedStake: wiringQueuedStake,
                globalReporting: globalReporting,
                lastReportedActivatedStake: lastReportedActivatedStake,
                checkpointEpoch: checkpointEpoch
            }),
            queuedAssets_,
            stakeCheckpoints,
            epochController
        );
        VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.chargeExitFees(
            gross,
            split,
            feesEnabled,
            factory,
            feeRecipient,
            epochController,
            totalFeesPaid,
            result.pull.userDepositsPool
        );
        result.feeResult.totalFeesPaid = paid.totalFeesPaid;
        result.feeResult.userDepositsPool = paid.userDepositsPool;
        IERC20(IVault4626(address(this)).asset()).safeTransfer(receiver, toReceiver);
        emit Withdraw(caller, receiver, owner, toReceiver, shares);

        address asset = IVault4626(address(this)).asset();
        _verifyAccountingInvariant(
            asset,
            rewardsReserve,
            _computeTotalAssets(asset, rewardsReserve, streamLocked, streamEnd, streamLastCrystallized)
        );
    }

    function _getNextActivationEpochId(uint256 currentEpochId) private pure returns (uint256) {
        if (currentEpochId == 0) {
            return 1;
        }
        return currentEpochId + 1;
    }

    function _registerPendingActivation(IEpochController epochController, uint256 activationEpoch) private {
        try epochController.registerPendingActivation(activationEpoch) {} catch {}
    }

    function _deductFromPools(uint256 amount, uint256 userDepositsPool) internal pure returns (uint256 remaining, uint256 newUserDepositsPool) {
        remaining = amount;
        newUserDepositsPool = userDepositsPool;
        if (remaining > 0 && newUserDepositsPool > 0) {
            uint256 fromB1 = remaining > newUserDepositsPool ? newUserDepositsPool : remaining;
            newUserDepositsPool -= fromB1;
            remaining -= fromB1;
        }
    }

    function _vestedPending(
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        uint256 totalSupply_
    ) internal view returns (uint256) {
        if (streamLocked == 0 || totalSupply_ == 0) {
            return 0;
        }
        if (block.timestamp >= streamEnd) {
            return streamLocked;
        }
        if (streamEnd <= streamLastCrystallized) {
            return 0;
        }
        uint256 elapsed = block.timestamp - streamLastCrystallized;
        uint256 duration = streamEnd - streamLastCrystallized;
        return (streamLocked * elapsed) / duration;
    }

    function _crystallizeStream(
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        uint256 rewardsReserve,
        uint256 userDepositsPool
    ) internal returns (CrystallizeResult memory result) {
        result.stream = StreamSnapshot({
            streamLocked: streamLocked,
            streamEnd: streamEnd,
            streamLastCrystallized: streamLastCrystallized
        });
        result.rewardsReserve = rewardsReserve;
        result.userDepositsPool = userDepositsPool;

        if (result.stream.streamLocked == 0) {
            return result;
        }

        uint256 supply = IVaultERC20(address(this)).totalSupply();
        if (supply == 0) {
            if (block.timestamp > result.stream.streamLastCrystallized) {
                result.stream.streamEnd += block.timestamp - result.stream.streamLastCrystallized;
                result.stream.streamLastCrystallized = block.timestamp;
            }
            return result;
        }

        uint256 vested = _vestedPending(
            result.stream.streamLocked,
            result.stream.streamEnd,
            result.stream.streamLastCrystallized,
            supply
        );
        if (vested == 0) {
            return result;
        }

        result.rewardsReserve -= vested;
        result.stream.streamLocked -= vested;
        result.userDepositsPool += vested;
        result.stream.streamLastCrystallized = block.timestamp;

        if (result.stream.streamLocked == 0) {
            result.stream.streamEnd = block.timestamp;
        }

        emit RewardsCrystallized(vested, result.stream.streamLocked, result.stream.streamEnd);
    }

    function _scheduleStream(
        uint256 epochId,
        uint256 netAmount,
        uint256 rewardUnlockDuration,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) internal returns (StreamSnapshot memory stream) {
        stream = StreamSnapshot({
            streamLocked: streamLocked,
            streamEnd: streamEnd,
            streamLastCrystallized: streamLastCrystallized
        });

        if (netAmount == 0) {
            return stream;
        }

        uint256 ts = block.timestamp;
        uint256 oldLocked = stream.streamLocked;
        stream.streamLocked = oldLocked + netAmount;

        uint256 newDuration;
        if (oldLocked == 0) {
            stream.streamLastCrystallized = ts;
            newDuration = rewardUnlockDuration;
        } else {
            uint256 remainingTime = stream.streamEnd > ts ? stream.streamEnd - ts : 0;
            newDuration = (oldLocked * remainingTime + netAmount * rewardUnlockDuration) / stream.streamLocked;
        }

        stream.streamEnd = ts + newDuration;
        emit RewardsStreamScheduled(epochId, netAmount, stream.streamLocked, stream.streamEnd);
    }

    function _computeTotalAssets(
        address asset,
        uint256 rewardsReserve,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized
    ) internal view returns (uint256) {
        uint256 actualBalance = IERC20(asset).balanceOf(address(this));

        if (rewardsReserve > actualBalance) {
            return 0;
        }

        uint256 vested = _vestedPending(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            IVaultERC20(address(this)).totalSupply()
        );
        return actualBalance - rewardsReserve + vested;
    }

    function _verifyAccountingInvariant(
        address asset,
        uint256 rewardsReserve,
        uint256 totalAssets_
    ) internal view {
        uint256 actualBalance = IERC20(asset).balanceOf(address(this));

        require(actualBalance >= rewardsReserve, "Vault: critical accounting error - reserve exceeds balance");

        uint256 expectedBalance = totalAssets_ + rewardsReserve;
        require(actualBalance == expectedBalance, "Vault: accounting error");
    }

    function _syncUnexpectedBalance(
        address asset,
        uint256 userDepositsPool,
        uint256 activatedStakePool,
        uint256 totalQueuedInAllSleeves,
        uint256 rewardsReserve
    ) internal view returns (uint256 newUserDepositsPool) {
        uint256 actualBalance = IERC20(asset).balanceOf(address(this));
        uint256 expectedBuckets = userDepositsPool + activatedStakePool + totalQueuedInAllSleeves;
        uint256 expectedTotal = expectedBuckets + rewardsReserve;

        newUserDepositsPool = userDepositsPool;
        if (actualBalance > expectedTotal) {
            newUserDepositsPool += actualBalance - expectedTotal;
        }
    }

    function _effectiveCheckpointEpoch(IEpochController epochController) internal view returns (uint256) {
        if (address(epochController) == address(0)) {
            return 0;
        }
        uint256 currentEpochId = epochController.currentEpochId();
        if (currentEpochId == 0) {
            return 1;
        }
        if (epochController.isEpochActive(currentEpochId)) {
            return currentEpochId;
        }
        return currentEpochId + 1;
    }

    function _recordStakeCheckpoint(
        uint256 effectiveEpoch,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 gv3ActivatedStake
    ) internal returns (uint256 newLastReportedActivatedStake) {
        newLastReportedActivatedStake = lastReportedActivatedStake;

        uint256 len = stakeCheckpoints.length;
        if (len > 0 && effectiveEpoch < stakeCheckpoints[len - 1].epoch) {
            effectiveEpoch = stakeCheckpoints[len - 1].epoch;
        }
        uint256 finalized = epochController.lastFinalizedEpoch();
        if (finalized > 0 && effectiveEpoch <= finalized) {
            effectiveEpoch = finalized + 1;
        }
        if (len > 0 && stakeCheckpoints[len - 1].epoch == effectiveEpoch) {
            stakeCheckpoints[len - 1].stake = gv3ActivatedStake;
        } else {
            stakeCheckpoints.push(
                VaultStorageTypes.StakeCheckpoint({epoch: effectiveEpoch, stake: gv3ActivatedStake})
            );
        }
        emit StakeCheckpointRecorded(effectiveEpoch, gv3ActivatedStake);

        if (globalReporting) {
            uint256 gv3Stake = gv3ActivatedStake;
            uint256 prev = newLastReportedActivatedStake;
            if (prev != gv3Stake) {
                newLastReportedActivatedStake = gv3Stake;
                epochController.recordVaultActivatedStakeDelta(effectiveEpoch, prev, gv3Stake);
            }
        }
    }

    function _increaseQueuedStake(
        uint256 amount,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake
    ) internal pure returns (uint256 newTotalQueuedAssets, uint256 newWiringQueuedStake) {
        return (totalQueuedAssets + amount, wiringQueuedStake + amount);
    }

    function _decreaseQueuedStake(
        uint256 amount,
        uint256 totalQueuedAssets,
        uint256 wiringQueuedStake
    ) internal pure returns (uint256 newTotalQueuedAssets, uint256 newWiringQueuedStake) {
        return (totalQueuedAssets - amount, wiringQueuedStake - amount);
    }

    function _increaseActivatedStake(
        uint256 amount,
        uint256 checkpointEpoch,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake
    ) internal returns (ActivatedStakeMutation memory result) {
        result.activatedStakePool = activatedStakePool + amount;
        result.gv3ActivatedStake = gv3ActivatedStake + amount;
        result.lastReportedActivatedStake = _recordStakeCheckpoint(
            checkpointEpoch,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake,
            result.gv3ActivatedStake
        );
    }

    function _decreaseActivatedStake(
        uint256 amount,
        uint256 checkpointEpoch,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController,
        bool globalReporting,
        uint256 lastReportedActivatedStake
    ) internal returns (ActivatedStakeMutation memory result) {
        result.activatedStakePool = activatedStakePool - amount;
        result.gv3ActivatedStake = gv3ActivatedStake - amount;
        result.lastReportedActivatedStake = _recordStakeCheckpoint(
            checkpointEpoch,
            stakeCheckpoints,
            epochController,
            globalReporting,
            lastReportedActivatedStake,
            result.gv3ActivatedStake
        );
    }

    function _stakeAtEpochClose(
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        uint256 epochId
    ) internal view returns (uint256) {
        uint256 len = stakeCheckpoints.length;
        if (len == 0 || stakeCheckpoints[0].epoch > epochId) {
            return 0;
        }
        uint256 lo = 0;
        uint256 hi = len - 1;
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (stakeCheckpoints[mid].epoch <= epochId) {
                lo = mid;
            } else {
                hi = mid - 1;
            }
        }
        return stakeCheckpoints[lo].stake;
    }

    function _rawQueuedAssets(
        mapping(address => uint256) storage queuedAssets_,
        mapping(address => uint256) storage userQueueForEpoch,
        address user,
        uint256 lastActivatedEpochId
    ) internal view returns (uint256) {
        if (userQueueForEpoch[user] <= lastActivatedEpochId) {
            return 0;
        }
        return queuedAssets_[user];
    }

    function _convertToSharesHelper(uint256 assets, Math.Rounding rounding) internal view returns (uint256) {
        uint256 supply = IVaultERC20(address(this)).totalSupply();
        if (supply == 0) {
            return assets;
        }
        return Math.mulDiv(assets, supply, IVault4626(address(this)).totalAssets() + 1, rounding);
    }

    function _syncGv3GlobalReporting(
        uint256 effectiveEpoch,
        bool globalReporting,
        uint256 gv3Stake,
        uint256 lastReportedActivatedStake,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) internal returns (uint256 newLastReportedActivatedStake) {
        newLastReportedActivatedStake = lastReportedActivatedStake;
        if (!globalReporting) {
            return newLastReportedActivatedStake;
        }
        uint256 prev = newLastReportedActivatedStake;
        if (prev != gv3Stake) {
            newLastReportedActivatedStake = gv3Stake;
            epochController.recordVaultActivatedStakeDelta(effectiveEpoch, prev, gv3Stake);
        }
        newLastReportedActivatedStake = _recordStakeCheckpoint(
            effectiveEpoch,
            stakeCheckpoints,
            epochController,
            globalReporting,
            newLastReportedActivatedStake,
            gv3Stake
        );
    }

    function pullGrossFromPoolsScalars(
        address owner,
        uint256 gross,
        uint256 userDepositsPool,
        uint256 totalQueuedAssets,
        uint256 ownerQueued,
        uint256 activatedStakePool,
        uint256 gv3ActivatedStake,
        uint256 wiringQueuedStake,
        bool globalReporting,
        uint256 lastReportedActivatedStake,
        uint256 checkpointEpoch,
        mapping(address => uint256) storage queuedAssets_,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        IEpochController epochController
    ) external returns (PullGrossFromPoolsResult memory result) {
        return _pullGrossFromPools(
            PullGrossFromPoolsParams({
                owner: owner,
                gross: gross,
                userDepositsPool: userDepositsPool,
                totalQueuedAssets: totalQueuedAssets,
                ownerQueued: ownerQueued,
                activatedStakePool: activatedStakePool,
                gv3ActivatedStake: gv3ActivatedStake,
                wiringQueuedStake: wiringQueuedStake,
                globalReporting: globalReporting,
                lastReportedActivatedStake: lastReportedActivatedStake,
                checkpointEpoch: checkpointEpoch
            }),
            queuedAssets_,
            stakeCheckpoints,
            epochController
        );
    }

    function processInjectionScalars(
        uint256 epochId,
        uint256 amount,
        bool feesEnabled,
        address factory,
        uint16 effectiveInjectionManagerBps,
        address feeRecipient,
        uint256 totalFeesPaid,
        uint256 userDepositsPool,
        uint256 rewardsReserve,
        uint256 rewardUnlockDuration,
        uint256 streamLocked,
        uint256 streamEnd,
        uint256 streamLastCrystallized,
        IEpochController epochController
    ) external returns (ProcessInjectionResult memory result) {
        return _processInjectionRewards(
            ProcessInjectionParams({
                epochId: epochId,
                amount: amount,
                feesEnabled: feesEnabled,
                factory: factory,
                effectiveInjectionManagerBps: effectiveInjectionManagerBps,
                feeRecipient: feeRecipient,
                totalFeesPaid: totalFeesPaid,
                userDepositsPool: userDepositsPool,
                rewardsReserve: rewardsReserve,
                rewardUnlockDuration: rewardUnlockDuration,
                streamLocked: streamLocked,
                streamEnd: streamEnd,
                streamLastCrystallized: streamLastCrystallized
            }),
            epochController
        );
    }

    function accrueManagementFeeScalars(
        uint256 epochId,
        uint256 base,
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
    )
        external
        returns (
            uint256 newLastManagementFeeEpoch,
            PayoutFeeResult memory feeResult,
            uint256 newUserDepositsPool,
            ActivatedStakeMutation memory stakeResult
        )
    {
        return _accrueManagementFeeCore(
            AccrueManagementFeeParams({
                epochId: epochId,
                base: base,
                factory: factory,
                effectiveManagementManagerBps: effectiveManagementManagerBps,
                feeRecipient: feeRecipient,
                totalFeesPaid: totalFeesPaid,
                userDepositsPool: userDepositsPool,
                activatedStakePool: activatedStakePool,
                gv3ActivatedStake: gv3ActivatedStake,
                globalReporting: globalReporting,
                lastReportedActivatedStake: lastReportedActivatedStake,
                rewardsReserve: rewardsReserve,
                streamLocked: streamLocked,
                streamEnd: streamEnd,
                streamLastCrystallized: streamLastCrystallized
            }),
            epochController,
            stakeCheckpoints
        );
    }

    function queuedAssetsFor(
        mapping(address => uint256) storage queuedAssets_,
        mapping(address => uint256) storage userQueueForEpoch,
        address user,
        uint256 lastActivatedEpochId
    ) external view returns (uint256) {
        if (userQueueForEpoch[user] <= lastActivatedEpochId) {
            return 0;
        }
        return queuedAssets_[user];
    }

    function epochEndStake(
        IEpochController epochController,
        VaultStorageTypes.StakeCheckpoint[] storage stakeCheckpoints,
        uint256 epochId
    ) external view returns (uint256) {
        if (!epochController.isEpochClosed(epochId)) {
            return 0;
        }
        return _stakeAtEpochClose(stakeCheckpoints, epochId);
    }

    function registerWiringAdapter(
        bytes32 wiringId,
        address adapter,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled
    ) external {
        if (adapter == address(0)) revert("Vault: bad adapter");
        if (wirings[wiringId] != address(0)) revert("Vault: wiring exists");
        if (IVaultWiring(adapter).wiringId() != wiringId) revert("Vault: wiring id mismatch");
        wirings[wiringId] = adapter;
        wiringEnabled[wiringId] = true;
        emit WiringRegistered(wiringId, adapter);
    }

    function setWiringEnabledState(
        bytes32 wiringId,
        bool enabled,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled,
        mapping(bytes32 => uint256) storage wiringActivatedStake
    ) external {
        if (wirings[wiringId] == address(0)) revert("Vault: unknown wiring");
        if (!enabled && wiringActivatedStake[wiringId] > 0) revert("Vault: move stake before disable");
        wiringEnabled[wiringId] = enabled;
        emit WiringEnabledUpdated(wiringId, enabled);
    }

    function moveQueuedStakeBetween(
        bytes32 fromWiring,
        bytes32 toWiring,
        uint256 amount,
        mapping(bytes32 => address) storage wirings,
        mapping(bytes32 => bool) storage wiringEnabled,
        mapping(bytes32 => uint256) storage wiringQueuedStake
    ) external {
        if (fromWiring != toWiring) revert("Vault: queue pinned to sleeve");
        if (amount == 0) revert("Vault: zero amount");
        if (wirings[fromWiring] == address(0) || wirings[toWiring] == address(0)) revert("Vault: unknown wiring");
        if (!wiringEnabled[fromWiring] || !wiringEnabled[toWiring]) revert("Vault: wiring disabled");
        if (wiringQueuedStake[fromWiring] < amount) revert("Vault: insufficient wiring queue");
        wiringQueuedStake[fromWiring] -= amount;
        wiringQueuedStake[toWiring] += amount;
    }

    function _formatVaultIdDigits(uint256 idOneBased) internal pure returns (string memory) {
        if (idOneBased < 10) {
            return string(abi.encodePacked("00", Strings.toString(idOneBased)));
        }
        if (idOneBased < 100) {
            return string(abi.encodePacked("0", Strings.toString(idOneBased)));
        }
        return Strings.toString(idOneBased);
    }

    function erc20DisplayName(string memory vaultName_, uint256 vaultIdOneBased) external pure returns (string memory) {
        if (bytes(vaultName_).length > 0) {
            return string(abi.encodePacked(vaultName_, " \u2014 GV3 Vault"));
        }
        return string(
            abi.encodePacked("GV3 Vault #", _formatVaultIdDigits(vaultIdOneBased), " (pending)")
        );
    }
}
