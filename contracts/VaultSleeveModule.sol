// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./VaultStorageBase.sol";
import "./libraries/VaultSleeveLogic.sol";
import "./libraries/VaultLogic.sol";
import "./libraries/VaultFeeLogic.sol";
import "./libraries/FeeSplitLib.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title VaultSleeveModule
 * @dev Sleeve-heavy external entrypoints executed on the Vault proxy via delegatecall fallback.
 */
contract VaultSleeveModule is VaultStorageBase {
    using SafeERC20 for IERC20;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() VaultStorageBase() {}

    /// @notice Deterministic wiring id for a universe (`keccak256("universe:" + universeId)`).
    function universeWiringId(string calldata universeId) public pure returns (bytes32) {
        return keccak256(abi.encodePacked("universe:", universeId));
    }

    /// @notice Factory-only: bind the primary universe sleeve at vault creation.
    function initPrimarySleeve(bytes32 wiringId, string calldata projectRoot, address adapter) external onlyFactory {
        if (universeSleeves[wiringId].epochController != address(0)) revert Vault__SleeveExists();
        _registerSleeve(wiringId, address(epochController), address(rewardsPool), projectRoot, adapter);
        defaultWiringId = wiringId;
    }

    /// @notice Owner joins an additional universe sleeve on a foreign epoch stack.
    function joinUniverse(
        bytes32 wiringId,
        address controller,
        address pool,
        string calldata projectRoot,
        address adapter
    ) external onlyOwner {
        _bindSleeve(wiringId, controller, pool, projectRoot, adapter);
    }

    /// @notice Factory binds an additional universe sleeve (create-time or migration).
    function bindAdditionalSleeve(
        bytes32 wiringId,
        address controller,
        address pool,
        string calldata projectRoot,
        address adapter
    ) external onlyFactory {
        _bindSleeve(wiringId, controller, pool, projectRoot, adapter);
    }

    function _bindSleeve(
        bytes32 wiringId,
        address controller,
        address pool,
        string calldata projectRoot,
        address adapter
    ) internal {
        if (controller == address(0) || pool == address(0)) revert Vault__BadController();
        if (universeSleeves[wiringId].epochController != address(0)) revert Vault__SleeveExists();
        _registerSleeve(wiringId, controller, pool, projectRoot, adapter);
    }

    /// @notice Enable or disable a sleeve after stake has been moved out.
    function setSleeveEnabled(bytes32 wiringId, bool enabled) external onlyOwner {
        if (universeSleeves[wiringId].epochController == address(0)) revert Vault__UnknownSleeve();
        if (!enabled && (wiringActivatedStake[wiringId] > 0 || _sleeveQueued(wiringId) > 0)) {
            revert Vault__MoveStakeBeforeDisable();
        }
        universeSleeves[wiringId].enabled = enabled;
        wiringEnabled[wiringId] = enabled;
        emit UniverseSleeveEnabledUpdated(wiringId, enabled);
    }

    /// @notice Register an allowlisted wiring adapter (factory governance or factory at create).
    function registerWiring(bytes32 wiringId, address adapter) external {
        if (msg.sender != factory && msg.sender != owner()) revert Vault__NotAuthorized();
        VaultLogic.registerWiringAdapter(wiringId, adapter, wirings, wiringEnabled);
    }

    function setWiringEnabled(bytes32 wiringId, bool enabled) external onlyOwner {
        VaultLogic.setWiringEnabledState(wiringId, enabled, wirings, wiringEnabled, wiringActivatedStake);
    }

    /// @notice Move activated stake between wiring sub-ledgers (exclusive assignment; physical pool unchanged).
    function moveActivatedStake(bytes32 fromWiring, bytes32 toWiring, uint256 amount) external onlyOwner {
        IEpochController fromCtrl = _epochControllerForWiring(fromWiring);
        IEpochController toCtrl = _epochControllerForWiring(toWiring);
        _lastReportedActivatedStake = VaultLogic.moveActivatedStake(
            VaultLogic.MoveActivatedStakeParams({
                fromWiring: fromWiring,
                toWiring: toWiring,
                amount: amount,
                defaultWiringId: defaultWiringId,
                gv3ActivatedStake: wiringActivatedStake[defaultWiringId],
                globalReporting: _globalReporting,
                lastReportedActivatedStake: _lastReportedActivatedStake
            }),
            wirings,
            wiringEnabled,
            wiringActivatedStake,
            _stakeCheckpoints,
            fromCtrl
        );
        if (fromWiring != defaultWiringId && universeSleeves[fromWiring].epochController != address(0)) {
            _recordSleeveStakeCheckpoint(fromWiring);
        }
        if (toWiring != defaultWiringId && universeSleeves[toWiring].epochController != address(0)) {
            _recordSleeveStakeCheckpoint(toWiring);
        }
    }

    /// @notice Queued stake mobility (MVP: only default wiring holds queue; no-op transfer within default).
    function moveQueuedStake(bytes32 fromWiring, bytes32 toWiring, uint256 amount) external onlyOwner {
        VaultLogic.moveQueuedStakeBetween(fromWiring, toWiring, amount, wirings, wiringEnabled, wiringQueuedStake);
    }

    function effectiveEntryManagerBps() public view returns (uint16) {
        return VaultLogic.effectiveOwnerBps(pendingEntryManagerBps, entryManagerBps, epochController);
    }

    function effectiveInjectionManagerBps() public view returns (uint16) {
        return VaultLogic.effectiveOwnerBps(pendingInjectionManagerBps, injectionManagerBps, epochController);
    }

    function effectiveManagementManagerBps() public view returns (uint16) {
        return VaultLogic.effectiveOwnerBps(pendingManagementManagerBps, managementManagerBps, epochController);
    }

    function scheduleOwnerFeeIncrease(uint8 kind, uint16 newBps) external onlyOwner {
        VaultSleeveLogic.scheduleOwnerFeeFlow(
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

    function setOwnerFeeDecrease(uint8 kind, uint16 newBps) external onlyOwner {
        VaultLogic.SetOwnerFeeDecreaseResult memory result = VaultSleeveLogic.setOwnerFeeDecreaseFlow(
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
        entryManagerBps = result.entryManagerBps;
        injectionManagerBps = result.injectionManagerBps;
        managementManagerBps = result.managementManagerBps;
        exitVaultBps = result.exitVaultBps;
    }

    function applyPendingOwnerFees() external {
        VaultLogic.ApplyPendingOwnerFeesResult memory result = VaultSleeveLogic.applyPendingOwnerFeesFlow(
            entryManagerBps,
            injectionManagerBps,
            managementManagerBps,
            pendingEntryManagerBps,
            pendingInjectionManagerBps,
            pendingManagementManagerBps,
            epochController
        );
        entryManagerBps = result.entryManagerBps;
        injectionManagerBps = result.injectionManagerBps;
        managementManagerBps = result.managementManagerBps;
    }

    function queueExistingDeposit(uint256 assets) external onlyOwner nonReentrant {
        if (address(epochController) == address(0)) revert Vault__EpochOpen();
        _queueExistingDeposit(owner(), assets);
    }

    function queueExistingDepositFor(address user, uint256 assets) external nonReentrant {
        address vaultOwner = owner();
        if (user != vaultOwner) revert Vault__Unauthorized();
        if (msg.sender != vaultOwner && !isAuthorizedQueueCaller[msg.sender]) revert Vault__Unauthorized();
        _queueExistingDeposit(vaultOwner, assets);
    }

    function withdrawQueued(uint256 assets, address receiver) external onlyOwner nonReentrant {
        if (address(epochController) == address(0)) revert Vault__EpochOpen();
        _withdrawQueuedFromSleeve(defaultWiringId, assets, receiver);
    }

    function withdrawQueuedFromSleeve(bytes32 wiringId, uint256 assets, address receiver) public onlyOwner nonReentrant {
        _withdrawQueuedFromSleeve(wiringId, assets, receiver);
    }

    function _withdrawQueuedFromSleeve(bytes32 wiringId, uint256 assets, address receiver) internal {
        if (receiver == address(0)) revert Vault__InvalidReceiver();

        _refreshBuckets();

        if (_isPrimarySleeve(wiringId)) {
            (totalQueuedAssets, wiringQueuedStake[wiringId]) = VaultLogic.withdrawQueuedCore(
                assets,
                totalQueuedAssets,
                totalQueuedAssets,
                wiringQueuedStake[wiringId]
            );
        } else {
            (sleeveTotalQueued[wiringId], wiringQueuedStake[wiringId]) = VaultLogic.withdrawQueuedCore(
                assets,
                sleeveTotalQueued[wiringId],
                sleeveTotalQueued[wiringId],
                wiringQueuedStake[wiringId]
            );
        }
        _clearPendingActivationIfEmpty(wiringId);

        IERC20(asset()).safeTransfer(receiver, assets);
    }

    function redeemSharesInternal(
        uint256 shares,
        address receiver,
        address owner,
        address caller
    ) external returns (uint256 assetsOut) {
        if (receiver == address(0)) revert Vault__InvalidReceiver();

        VaultLogic.BeginRedeemResult memory begun = VaultSleeveLogic.beginRedeemFlow(
            owner,
            shares,
            _feesEnabled(),
            factory,
            exitVaultBps,
            lastDepositEpoch[owner],
            rewardsReserve,
            userDepositsPool,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            activatedStakePool,
            _queuedInAllSleeves(),
            epochController
        );
        rewardsReserve = begun.rewardsReserve;
        userDepositsPool = begun.userDepositsPool;
        streamLocked = begun.stream.streamLocked;
        streamEnd = begun.stream.streamEnd;
        streamLastCrystallized = begun.stream.streamLastCrystallized;

        if (caller != owner) {
            _spendAllowance(owner, caller, shares);
        }
        _burn(owner, shares);

        uint256 checkpointEpoch = address(epochController) == address(0)
            ? 0
            : VaultLogic.effectiveCheckpointEpoch(epochController);
        _pullGrossFromPoolsMultiSleeve(owner, begun.gross, checkpointEpoch);

        VaultFeeLogic.PayoutFeeResult memory paid = VaultFeeLogic.chargeExitFees(
            begun.gross,
            begun.split,
            _feesEnabled(),
            factory,
            feeRecipient,
            epochController,
            totalFeesPaid,
            userDepositsPool
        );
        totalFeesPaid = paid.totalFeesPaid;
        userDepositsPool = paid.userDepositsPool;

        IERC20(asset()).safeTransfer(receiver, begun.toReceiver);
        emit VaultLogic.Withdraw(caller, receiver, owner, begun.toReceiver, shares);

        _verifyAccountingInvariant();
        for (uint256 i = 0; i < sleeveIdList.length; i++) {
            _clearPendingActivationIfEmpty(sleeveIdList[i]);
        }

        return begun.toReceiver;
    }

    function withdrawActivatedStake(uint256 amount) external onlyOwner nonReentrant {
        if (_anyMaturedUnsettledQueue()) {
            revert Vault__SettleMaturedQueueFirst();
        }

        _verifyAccountingInvariant();

        uint256 checkpointEpoch = VaultLogic.effectiveCheckpointEpoch(epochController);
        _withdrawActivatedStakeProRata(amount, checkpointEpoch);
        emit ActivatedStakeReturnedToDeposits(amount);

        _verifyAccountingInvariant();
    }

    function _prepareReceivedRewards(uint256 amount) internal {
        if (msg.sender != epochManager && msg.sender != address(rewardsPool) && poolToSleeve[msg.sender] == bytes32(0)) {
            revert Vault__OnlyRewardsPoolOrEpochManager();
        }
        if (amount == 0) revert Vault__AmountMustBePositive();

        VaultLogic.CrystallizeResult memory crystallized = VaultLogic.crystallizeStream(
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            rewardsReserve,
            userDepositsPool
        );
        rewardsReserve = crystallized.rewardsReserve;
        userDepositsPool = crystallized.userDepositsPool;
        streamLocked = crystallized.stream.streamLocked;
        streamEnd = crystallized.stream.streamEnd;
        streamLastCrystallized = crystallized.stream.streamLastCrystallized;

        uint256 accounted = userDepositsPool + activatedStakePool + _queuedInAllSleeves() + rewardsReserve;
        uint256 balance = IERC20(asset()).balanceOf(address(this));
        uint256 received = balance > accounted ? balance - accounted : 0;
        if (received < amount) revert Vault__RewardNotReceived();
    }

    function _applyRewardResult(VaultLogic.ProcessInjectionResult memory result) internal {
        totalFeesPaid = result.feeResult.totalFeesPaid;
        userDepositsPool = result.feeResult.userDepositsPool;
        rewardsReserve = result.rewardsReserve;
        streamLocked = result.stream.streamLocked;
        streamEnd = result.stream.streamEnd;
        streamLastCrystallized = result.stream.streamLastCrystallized;
        _verifyAccountingInvariant();
    }

    function onRewardsReceived(uint256 epochId, uint256 amount) external {
        _prepareReceivedRewards(amount);
        _applyRewardResult(
            VaultSleeveLogic.onRewardsReceivedFlow(
                epochId,
                amount,
                _feesEnabled(),
                factory,
                effectiveInjectionManagerBps(),
                feeRecipient,
                totalFeesPaid,
                userDepositsPool,
                rewardsReserve,
                rewardUnlockDuration,
                streamLocked,
                streamEnd,
                streamLastCrystallized,
                epochController
            )
        );
    }

    function onRewardsReceivedImmediate(uint256 epochId, uint256 amount) external {
        _prepareReceivedRewards(amount);
        _applyRewardResult(
            VaultSleeveLogic.onRewardsReceivedImmediateFlow(
                epochId,
                amount,
                _feesEnabled(),
                factory,
                effectiveInjectionManagerBps(),
                feeRecipient,
                totalFeesPaid,
                userDepositsPool,
                rewardsReserve,
                streamLocked,
                streamEnd,
                streamLastCrystallized,
                epochController
            )
        );
    }

    function accrueManagementFee(uint256 epochId) external nonReentrant {
        if (!epochController.isEpochClosed(epochId)) revert Vault__EpochOpen();
        if (epochId <= lastManagementFeeEpoch) revert Vault__AlreadyAccrued();
        if (!_feesEnabled()) revert Vault__FeesDisabled();

        uint256 base = VaultSleeveLogic.totalStakeAtManagementFeeEpoch(
            sleeveIdList,
            defaultWiringId,
            epochController,
            universeSleeves,
            _sleeveStakeCheckpoints,
            _stakeCheckpoints,
            epochId
        );
        lastManagementFeeEpoch = epochId;
        if (base == 0) {
            return;
        }

        VaultSleeveLogic.ManagementFeeAccrualPlan memory plan = VaultSleeveLogic.planManagementFeeAccrual(
            base,
            factory,
            effectiveManagementManagerBps(),
            userDepositsPool
        );
        if (plan.totalFee == 0) {
            return;
        }

        userDepositsPool = plan.newUserDepositsPool;
        if (plan.remainingFromActivated > 0) {
            require(activatedStakePool >= plan.remainingFromActivated, "Vault: insufficient for fee");
            uint256 idleBefore = userDepositsPool;
            _withdrawActivatedStakeProRata(
                plan.remainingFromActivated,
                VaultLogic.effectiveCheckpointEpoch(epochController)
            );
            userDepositsPool = idleBefore;
        }

        VaultFeeLogic.PayoutFeeResult memory paid = VaultSleeveLogic.payoutManagementFeeAccrual(
            base,
            plan.split,
            factory,
            feeRecipient,
            epochController,
            totalFeesPaid,
            userDepositsPool
        );
        totalFeesPaid = paid.totalFeesPaid;
        userDepositsPool = paid.userDepositsPool;
        _verifyAccountingInvariant();
    }

    function reportsToAccumulator() external view returns (bool) {
        bytes32 wiringId = poolToSleeve[msg.sender];
        if (wiringId != bytes32(0)) {
            return _sleeveGlobalReportingFlag(wiringId);
        }
        return _globalReporting;
    }

    function getEpochEndStake(uint256 epochId) external view returns (uint256) {
        bytes32 wiringId = poolToSleeve[msg.sender];
        if (wiringId != bytes32(0)) {
            VaultStorageTypes.StakeCheckpoint[] storage checkpoints = _isPrimarySleeve(wiringId)
                ? _stakeCheckpoints
                : _sleeveStakeCheckpoints[wiringId];
            return VaultLogic.epochEndStake(_sleeveController(wiringId), checkpoints, epochId);
        }
        return VaultLogic.epochEndStake(epochController, _stakeCheckpoints, epochId);
    }

    function joinGlobalStakeAccounting() external returns (uint256 stake, uint256 effectiveEpoch) {
        bytes32 wiringId = _requireSleeveController();
        bool globalReporting;
        uint256 lastReported;
        (globalReporting, lastReported, stake, effectiveEpoch) = VaultSleeveLogic.joinGlobalStakeAccountingForSleeve(
            wiringId,
            wiringActivatedStake,
            IEpochController(msg.sender)
        );
        _setSleeveGlobalReporting(wiringId, globalReporting);
        _setSleeveLastReported(wiringId, lastReported);
    }

    function leaveGlobalStakeAccounting() external returns (uint256 stake, uint256 effectiveEpoch) {
        bytes32 wiringId = _requireSleeveController();
        bool globalReporting;
        uint256 lastReported;
        (globalReporting, lastReported, stake, effectiveEpoch) = VaultSleeveLogic.leaveGlobalStakeAccountingForSleeve(
            _sleeveLastReported(wiringId),
            IEpochController(msg.sender)
        );
        _setSleeveLastReported(wiringId, lastReported);
        _setSleeveGlobalReporting(wiringId, globalReporting);
    }

    function stakeAtEpochClose(uint256 epochId) public view returns (uint256) {
        return _stakeAtEpochClose(epochId);
    }

    function queueToSleeve(bytes32 wiringId, uint256 assets) external onlyOwner nonReentrant {
        _queueToSleeve(owner(), wiringId, assets);
    }

    function queueToSleeveFor(address user, bytes32 wiringId, uint256 assets) external nonReentrant {
        address vaultOwner = owner();
        if (user != vaultOwner) revert Vault__Unauthorized();
        if (msg.sender != vaultOwner && !isAuthorizedQueueCaller[msg.sender]) revert Vault__Unauthorized();
        _queueToSleeve(vaultOwner, wiringId, assets);
    }

    function settleQueuedActivation() public {
        settleSleeveQueuedActivation(defaultWiringId);
    }

    function settleSleeveQueuedActivation(bytes32 wiringId) public {
        uint256 activateAmount = wiringQueuedStake[wiringId];
        if (activateAmount == 0) {
            return;
        }
        if (_isPrimarySleeve(wiringId)) {
            _settlePrimaryQueuedActivation(wiringId, activateAmount);
        } else {
            _settleSecondaryQueuedActivation(wiringId, activateAmount);
        }
        _clearPendingActivationIfEmpty(wiringId);
        _verifyAccountingInvariant();
    }

    function _settlePrimaryQueuedActivation(bytes32 wiringId, uint256 activateAmount) internal {
        VaultSleeveLogic.SettleSleeveScalars memory result = VaultSleeveLogic.settleSleeveQueuedActivationScalars(
            totalQueuedAssets,
            wiringQueuedStake[wiringId],
            activateAmount,
            queuedActivationEpoch,
            lastActivatedEpochId,
            activatedStakePool,
            wiringActivatedStake[wiringId],
            _globalReporting,
            _lastReportedActivatedStake,
            _stakeCheckpoints,
            _sleeveController(wiringId)
        );
        totalQueuedAssets = result.totalQueuedAssets;
        lastActivatedEpochId = result.lastActivatedEpochId;
        wiringQueuedStake[wiringId] = result.wiringQueuedStake;
        activatedStakePool = result.activatedStakePool;
        wiringActivatedStake[wiringId] = result.wiringActivatedStake;
        _lastReportedActivatedStake = result.lastReportedActivatedStake;
    }

    function _settleSecondaryQueuedActivation(bytes32 wiringId, uint256 activateAmount) internal {
        VaultLogic.SettleQueuedActivationResult memory result = VaultLogic.settleQueuedActivation(
            sleeveTotalQueued[wiringId],
            wiringQueuedStake[wiringId],
            activateAmount,
            sleeveQueuedActivationEpoch[wiringId],
            sleeveLastActivatedEpochId[wiringId],
            activatedStakePool,
            wiringActivatedStake[wiringId],
            _sleeveGlobalReportingFlag(wiringId),
            _sleeveLastReported(wiringId),
            _stakeCheckpointsFor(wiringId),
            _sleeveController(wiringId)
        );
        sleeveTotalQueued[wiringId] = result.totalQueuedAssets;
        sleeveLastActivatedEpochId[wiringId] = result.lastActivatedEpochId;
        wiringQueuedStake[wiringId] = result.wiringQueuedStake;
        activatedStakePool = result.activatedStakePool;
        wiringActivatedStake[wiringId] = result.gv3ActivatedStake;
        _setSleeveLastReported(wiringId, result.lastReportedActivatedStake);
    }

    function sleeveCount() external view returns (uint256) {
        return sleeveIdList.length;
    }

    function sleeveIdAt(uint256 index) external view returns (bytes32) {
        return sleeveIdList[index];
    }
}
