// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/IERC20Upgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./interfaces/IVault.sol";
import "./interfaces/IVaultFactory.sol";
import "./interfaces/IEpochController.sol";
import "./interfaces/IRewardsPool.sol";
import "./libraries/VaultLogic.sol";
import "./libraries/VaultSleeveLogic.sol";
import "./libraries/VaultStorageTypes.sol";

/**
 * @title VaultStorageBase
 * @dev Shared storage layout, errors, events, and internal helpers for Vault + VaultSleeveModule.
 */
abstract contract VaultStorageBase is Initializable, ERC4626Upgradeable, ReentrancyGuardUpgradeable, OwnableUpgradeable {
    using SafeERC20 for IERC20;

    error Vault__BadController();
    error Vault__BadRewardsPool();
    error Vault__BadVaultId();
    error Vault__BadFactory();
    error Vault__MinDepositRequired();
    error Vault__EntryMgrFeeTooHigh();
    error Vault__ExitVaultFeeTooHigh();
    error Vault__InjMgrFeeTooHigh();
    error Vault__MgmtMgrFeeTooHigh();
    error Vault__OnlyFactory();
    error Vault__NotAuthorized();
    error Vault__BadAdapter();
    error Vault__WiringExists();
    error Vault__WiringIdMismatch();
    error Vault__UnknownWiring();
    error Vault__MoveStakeBeforeDisable();
    error Vault__SameWiring();
    error Vault__ZeroAmount();
    error Vault__WiringDisabled();
    error Vault__InsufficientWiringStake();
    error Vault__InsufficientWiringQueue();
    error Vault__BadEpochManager();
    error Vault__BadFee();
    error Vault__PendingFee();
    error Vault__BadFeeKind();
    error Vault__NotDecrease();
    error Vault__UnlockTooShort();
    error Vault__UnlockTooLong();
    error Vault__DepositsPaused();
    error Vault__AmountBelowMinDeposit();
    error Vault__InvalidReceiver();
    error Vault__OnlyEpochController();
    error Vault__Unauthorized();
    error Vault__InsufficientQueuedBalance();
    error Vault__QueuedAlreadyActivated();
    error Vault__WithdrawalLocked();
    error Vault__AmountMustBePositive();
    error Vault__InsufficientActivatedStake();
    error Vault__SettleMaturedQueueFirst();
    error Vault__OnlyRewardsPoolOrEpochManager();
    error Vault__EpochOpen();
    error Vault__AlreadyAccrued();
    error Vault__FeesDisabled();
    error Vault__InvalidRecipient();
    error Vault__InsufficientReserve();
    error Vault__ExitFeeIncrease();
    error Vault__InvalidFeeRecipient();
    error Vault__InvalidCaller();
    error Vault__NameTooLong();
    error Vault__NotApproved();
    error Vault__SleeveExists();
    error Vault__UnknownSleeve();
    error Vault__SleeveDisabled();
    error Vault__SleeveModuleAlreadySet();
    error Vault__SleeveModuleNotSet();
    error Vault__InvalidAllocation();
    error Vault__AllocationSumMismatch();
    error Vault__RewardNotReceived();
    error Vault__CannotRescueAsset();

    IEpochController public epochController;
    IRewardsPool public rewardsPool;
    address public epochManager;

    mapping(address => uint256) internal _queuedAssets; // deprecated: layout retained; bucket totals are authoritative
    mapping(address => uint256) public userQueueForEpoch; // deprecated: layout retained
    uint256 public lastActivatedEpochId;
    uint256 public queuedActivationEpoch;

    mapping(address => uint256) public lastDepositEpoch;

    uint256 public userDepositsPool;
    uint256 public activatedStakePool;
    uint256 public totalQueuedAssets;

    VaultStorageTypes.StakeCheckpoint[] internal _stakeCheckpoints;

    uint256 internal _lastReportedActivatedStake;
    bool internal _globalReporting;

    uint256 public rewardsReserve;
    uint256 public totalFeesPaid;
    address public feeRecipient;

    uint16 public entryManagerBps;
    uint16 public exitVaultBps;
    uint16 public exitVaultBpsMax;
    uint16 public injectionManagerBps;
    uint16 public managementManagerBps;
    uint256 public lastManagementFeeEpoch;

    VaultStorageTypes.PendingOwnerFee public pendingEntryManagerBps;
    VaultStorageTypes.PendingOwnerFee public pendingInjectionManagerBps;
    VaultStorageTypes.PendingOwnerFee public pendingManagementManagerBps;

    uint8 public constant FEE_KIND_ENTRY = 0;
    uint8 public constant FEE_KIND_EXIT = 1;
    uint8 public constant FEE_KIND_INJECTION = 2;
    uint8 public constant FEE_KIND_MANAGEMENT = 3;

    IVault.VaultParams public vaultParams;

    bool public depositsPaused;

    mapping(address => bool) public isAuthorizedQueueCaller;

    uint256 public constant MAX_NAME_BYTES = 64;
    string public vaultName;
    string public creatorLabel;
    uint256 public vaultIdOneBased;
    address public factory;

    bytes32 public constant DEFAULT_WIRING_ID = keccak256("gv3");
    bytes32 public defaultWiringId;
    mapping(bytes32 => address) public wirings;
    mapping(bytes32 => uint256) public wiringActivatedStake;
    mapping(bytes32 => uint256) public wiringQueuedStake;
    mapping(bytes32 => bool) public wiringEnabled;

    mapping(bytes32 => VaultStorageTypes.UniverseSleeve) public universeSleeves;
    mapping(address => bytes32) public controllerToSleeve;
    mapping(address => bytes32) public poolToSleeve;
    bytes32[] public sleeveIdList;
    mapping(bytes32 => uint256) public sleeveTotalQueued;
    mapping(bytes32 => uint256) public sleeveQueuedActivationEpoch;
    mapping(bytes32 => uint256) public sleeveLastActivatedEpochId;
    mapping(bytes32 => mapping(address => uint256)) internal _sleeveQueuedAssets; // deprecated: layout retained
    mapping(bytes32 => mapping(address => uint256)) public sleeveUserQueueForEpoch; // deprecated: layout retained
    mapping(bytes32 => bool) internal _sleeveGlobalReporting;
    mapping(bytes32 => uint256) internal _sleeveLastReportedActivatedStake;
    mapping(bytes32 => VaultStorageTypes.StakeCheckpoint[]) internal _sleeveStakeCheckpoints;

    uint256 public constant INJECTION_WINDOW_DURATION = 24 hours;

    uint256 public constant MIN_REWARD_UNLOCK_DURATION = 1 hours;
    uint256 public constant MAX_REWARD_UNLOCK_DURATION = 90 days;
    uint256 public constant DEFAULT_REWARD_UNLOCK_DURATION = 7 days;
    uint256 public rewardUnlockDuration;
    uint256 public streamLocked;
    uint256 public streamEnd;
    uint256 public streamLastCrystallized;

    address public sleeveModule;

    mapping(bytes32 => uint16) public sleeveAllocationBps;
    bool public autoQueueEnabled;

    event DepositQueuedV2(address indexed user, uint256 assets, uint256 queuedAssets);
    event DepositActivatedV2(address indexed user, uint256 assets, uint256 shares);
    event FeePaid(uint256 indexed epochId, address indexed feeRecipient, uint256 feeAmount);
    event FeeCollected(uint8 indexed kind, uint256 gross, uint256 burn, uint256 dao, uint256 manager, uint256 retained);
    event FeeIncreaseScheduled(uint8 indexed kind, uint16 newBps, uint256 effectiveEpoch);
    event OwnerFeeDecreased(uint8 indexed kind, uint16 newBps);
    event ReserveIncreased(uint256 indexed epochId, uint256 amountNet);
    event RewardsInjected(uint256 indexed epochId, uint256 amount);
    event ReserveWithdrawn(uint256 indexed epochId, address indexed to, uint256 amount);
    event VaultNameUpdatedV2(address indexed vaultAddress, string oldName, string newName);
    event EpochClosedV2(uint256 indexed epochId, uint256 totalAssets, uint256 rewardPot);
    event WithdrawalQueuedV2(address indexed user, uint256 amount);
    event DepositsPaused();
    event DepositsResumed();
    event FeeRecipientUpdated(address indexed newRecipient);
    event StakeCheckpointRecorded(uint256 indexed epoch, uint256 stake);
    event ActivatedStakeReturnedToDeposits(uint256 amount);
    event AuthorizedQueueCallerUpdated(address indexed caller, bool authorized);
    event EpochManagerUpdated(address indexed newEpochManager);
    event UniverseSleeveJoined(bytes32 indexed wiringId, address indexed epochController, address indexed rewardsPool, string projectRoot);
    event UniverseSleeveEnabledUpdated(bytes32 indexed wiringId, bool enabled);
    event RewardsStreamScheduled(uint256 indexed epochId, uint256 amount, uint256 streamLocked, uint256 unlockEnd);
    event RewardsCrystallized(uint256 amount, uint256 streamLockedRemaining, uint256 unlockEnd);
    event RewardUnlockDurationUpdated(uint256 oldDuration, uint256 newDuration);
    event VaultInitialized(address indexed vaultAddress);
    event WiringRegistered(bytes32 indexed wiringId, address indexed adapter);
    event WiringEnabledUpdated(bytes32 indexed wiringId, bool enabled);
    event ActivatedStakeMoved(bytes32 indexed fromWiring, bytes32 indexed toWiring, uint256 amount);
    event SleeveModuleInitialized(address indexed module);
    event SleeveAllocationsUpdated(bytes32[] wiringIds, uint16[] bps);
    event AutoQueueEnabledUpdated(bool enabled);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert Vault__OnlyFactory();
        _;
    }

    function _registerSleeve(
        bytes32 wiringId,
        address controller,
        address pool,
        string memory projectRoot,
        address adapter
    ) internal {
        if (adapter == address(0)) revert Vault__BadAdapter();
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

    function _isPrimarySleeve(bytes32 wiringId) internal view returns (bool) {
        return wiringId == defaultWiringId;
    }

    function _sleeveQueued(bytes32 wiringId) internal view returns (uint256) {
        if (_isPrimarySleeve(wiringId)) {
            return totalQueuedAssets;
        }
        return sleeveTotalQueued[wiringId];
    }

    function _sleeveController(bytes32 wiringId) internal view returns (IEpochController) {
        address c = universeSleeves[wiringId].epochController;
        if (c == address(0)) revert Vault__UnknownSleeve();
        return IEpochController(c);
    }

    function _epochControllerForWiring(bytes32 wiringId) internal view returns (IEpochController) {
        address c = universeSleeves[wiringId].epochController;
        if (c != address(0)) {
            return IEpochController(c);
        }
        return _sleeveController(defaultWiringId);
    }

    function _requireSleeveController() internal view returns (bytes32 wiringId) {
        wiringId = controllerToSleeve[msg.sender];
        if (wiringId == bytes32(0)) revert Vault__OnlyEpochController();
    }

    function _sleeveGlobalReportingFlag(bytes32 wiringId) internal view returns (bool) {
        return _isPrimarySleeve(wiringId) ? _globalReporting : _sleeveGlobalReporting[wiringId];
    }

    function _sleeveLastReported(bytes32 wiringId) internal view returns (uint256) {
        return _isPrimarySleeve(wiringId) ? _lastReportedActivatedStake : _sleeveLastReportedActivatedStake[wiringId];
    }

    function _setSleeveLastReported(bytes32 wiringId, uint256 value) internal {
        if (_isPrimarySleeve(wiringId)) {
            _lastReportedActivatedStake = value;
        } else {
            _sleeveLastReportedActivatedStake[wiringId] = value;
        }
    }

    function _setSleeveGlobalReporting(bytes32 wiringId, bool value) internal {
        if (_isPrimarySleeve(wiringId)) {
            _globalReporting = value;
        } else {
            _sleeveGlobalReporting[wiringId] = value;
        }
    }

    function _recordSleeveStakeCheckpoint(bytes32 wiringId) internal {
        IEpochController ctrl = _sleeveController(wiringId);
        uint256 eff = VaultLogic.effectiveCheckpointEpoch(ctrl);
        uint256 newLast = VaultLogic.recordStakeCheckpoint(
            eff,
            _stakeCheckpointsFor(wiringId),
            ctrl,
            _sleeveGlobalReportingFlag(wiringId),
            _sleeveLastReported(wiringId),
            wiringActivatedStake[wiringId]
        );
        _setSleeveLastReported(wiringId, newLast);
    }

    function _syncSleeveControllerReporting(bytes32 wiringId, IEpochController ctrl) internal {
        uint256 stake = wiringActivatedStake[wiringId];
        uint256 prev = _sleeveLastReported(wiringId);
        if (prev != stake) {
            uint256 eff = ctrl.currentEpochId();
            ctrl.recordVaultActivatedStakeDelta(eff, prev, stake);
            _setSleeveLastReported(wiringId, stake);
        }
    }

    function _feesEnabled() internal view returns (bool) {
        return IVaultFactory(factory).vaultStatus(address(this)) == IVaultFactory.VaultStatus.Approved;
    }

    function _depositsEnabled() internal view returns (bool) {
        return IVaultFactory(factory).vaultStatus(address(this)) == IVaultFactory.VaultStatus.Approved;
    }

    /** Sum of all queued stake buckets (primary `totalQueuedAssets` plus each secondary `sleeveTotalQueued`). */
    function _queuedInAllSleeves() internal view returns (uint256) {
        uint256 sum = totalQueuedAssets;
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            if (!_isPrimarySleeve(wiringId)) {
                sum += sleeveTotalQueued[wiringId];
            }
        }
        return sum;
    }

    function _sumWiringActivatedStake() internal view returns (uint256 total) {
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            total += wiringActivatedStake[sleeveIdList[i]];
        }
    }

    function _ownerQueuedOnSleeve(bytes32 wiringId, address user) internal view returns (uint256) {
        if (user != owner()) {
            return 0;
        }
        return _sleeveQueued(wiringId);
    }

    function _decreaseSleeveQueueBucket(bytes32 wiringId, uint256 amount) internal {
        if (_isPrimarySleeve(wiringId)) {
            (totalQueuedAssets, wiringQueuedStake[wiringId]) = VaultLogic.decreaseQueuedStake(
                amount,
                totalQueuedAssets,
                wiringQueuedStake[wiringId]
            );
        } else {
            (sleeveTotalQueued[wiringId], wiringQueuedStake[wiringId]) = VaultLogic.decreaseQueuedStake(
                amount,
                sleeveTotalQueued[wiringId],
                wiringQueuedStake[wiringId]
            );
        }
        _clearPendingActivationIfEmpty(wiringId);
    }

    function _decreaseOwnerQueueOnSleeve(bytes32 wiringId, address /* user */, uint256 amount) internal {
        _decreaseSleeveQueueBucket(wiringId, amount);
    }

    function _anyMaturedUnsettledQueue() internal view returns (bool) {
        return VaultSleeveLogic.anyMaturedUnsettledQueue(
            sleeveIdList,
            defaultWiringId,
            universeSleeves,
            totalQueuedAssets,
            sleeveTotalQueued,
            queuedActivationEpoch,
            sleeveQueuedActivationEpoch
        );
    }

    function _decreaseActivatedOnSleeve(bytes32 wiringId, uint256 amount, uint256 checkpointEpoch) internal {
        require(wiringActivatedStake[wiringId] >= amount, "Vault: insufficient wiring stake");
        activatedStakePool -= amount;
        wiringActivatedStake[wiringId] -= amount;
        uint256 newLast = VaultLogic.recordStakeCheckpoint(
            checkpointEpoch,
            _stakeCheckpointsFor(wiringId),
            _sleeveController(wiringId),
            _sleeveGlobalReportingFlag(wiringId),
            _sleeveLastReported(wiringId),
            wiringActivatedStake[wiringId]
        );
        _setSleeveLastReported(wiringId, newLast);
    }

    struct MultiSleevePullResult {
        bool deductedActivatedStake;
    }

    function _pullGrossFromPoolsMultiSleeve(
        address /* shareOwner */,
        uint256 gross,
        uint256 checkpointEpoch
    ) internal returns (MultiSleevePullResult memory result) {
        uint256 remaining = gross;

        if (remaining > 0 && userDepositsPool > 0) {
            uint256 fromIdle = remaining > userDepositsPool ? userDepositsPool : remaining;
            userDepositsPool -= fromIdle;
            remaining -= fromIdle;
        }

        uint256 len = sleeveIdList.length;
        if (remaining > 0 && len > 0) {
            uint256 operatorTotalQueued;
            for (uint256 i = 0; i < len; i++) {
                operatorTotalQueued += _sleeveQueued(sleeveIdList[i]);
            }
            if (operatorTotalQueued > 0) {
                uint256 fromQueue = remaining > operatorTotalQueued ? operatorTotalQueued : remaining;
                uint256 allocated;
                bytes32 lastQueuedSleeve;
                for (uint256 i = 0; i < len; i++) {
                    bytes32 wiringId = sleeveIdList[i];
                    uint256 sleeveQ = _sleeveQueued(wiringId);
                    if (sleeveQ == 0) {
                        continue;
                    }
                    lastQueuedSleeve = wiringId;
                    uint256 slice = (fromQueue * sleeveQ) / operatorTotalQueued;
                    if (slice > 0) {
                        _decreaseSleeveQueueBucket(wiringId, slice);
                        allocated += slice;
                    }
                }
                if (allocated < fromQueue && lastQueuedSleeve != bytes32(0)) {
                    _decreaseSleeveQueueBucket(lastQueuedSleeve, fromQueue - allocated);
                }
                remaining -= fromQueue;
            }
        }

        if (remaining > 0) {
            require(activatedStakePool >= remaining, "Vault: insufficient assets");
            result.deductedActivatedStake = true;

            uint256 totalWiringActivated = _sumWiringActivatedStake();
            require(totalWiringActivated >= remaining, "Vault: insufficient activated stake");

            uint256 fromAct = remaining;
            uint256 allocated;
            bytes32 lastActSleeve;
            for (uint256 i = 0; i < len; i++) {
                bytes32 wiringId = sleeveIdList[i];
                uint256 stake = wiringActivatedStake[wiringId];
                if (stake == 0) {
                    continue;
                }
                lastActSleeve = wiringId;
                uint256 slice = (fromAct * stake) / totalWiringActivated;
                if (slice > 0) {
                    _decreaseActivatedOnSleeve(wiringId, slice, checkpointEpoch);
                    allocated += slice;
                }
            }
            if (allocated < fromAct && lastActSleeve != bytes32(0)) {
                _decreaseActivatedOnSleeve(lastActSleeve, fromAct - allocated, checkpointEpoch);
            }
        }
    }

    function _withdrawActivatedStakeProRata(uint256 amount, uint256 checkpointEpoch) internal {
        require(amount > 0, "Vault: amount must be > 0");
        require(amount <= activatedStakePool, "Vault: insufficient activated stake");
        uint256 totalWiringActivated = _sumWiringActivatedStake();
        require(totalWiringActivated >= amount, "Vault: insufficient activated stake");

        uint256 allocated;
        bytes32 lastActSleeve;
        uint256 len = sleeveIdList.length;
        for (uint256 i = 0; i < len; i++) {
            bytes32 wiringId = sleeveIdList[i];
            uint256 stake = wiringActivatedStake[wiringId];
            if (stake == 0) {
                continue;
            }
            lastActSleeve = wiringId;
            uint256 slice = (amount * stake) / totalWiringActivated;
            if (slice > 0) {
                _decreaseActivatedOnSleeve(wiringId, slice, checkpointEpoch);
                allocated += slice;
            }
        }
        if (allocated < amount && lastActSleeve != bytes32(0)) {
            _decreaseActivatedOnSleeve(lastActSleeve, amount - allocated, checkpointEpoch);
        }
        userDepositsPool += amount;
    }

    function _refreshBuckets() internal {
        VaultLogic.RefreshBucketsResult memory refreshed = VaultLogic.refreshBuckets(
            asset(),
            userDepositsPool,
            activatedStakePool,
            _queuedInAllSleeves(),
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized
        );
        rewardsReserve = refreshed.rewardsReserve;
        userDepositsPool = refreshed.userDepositsPool;
        streamLocked = refreshed.stream.streamLocked;
        streamEnd = refreshed.stream.streamEnd;
        streamLastCrystallized = refreshed.stream.streamLastCrystallized;
    }

    function totalAssets() public view virtual override returns (uint256) {
        return VaultLogic.computeTotalAssets(
            asset(),
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized
        );
    }

    function _verifyAccountingInvariant() internal view {
        VaultLogic.verifyAccountingInvariant(asset(), rewardsReserve, totalAssets());
    }

    function _stakeAtEpochClose(uint256 epochId) internal view returns (uint256) {
        return VaultLogic.stakeAtEpochClose(_stakeCheckpoints, epochId);
    }

    function queuedAssets(address user) public view returns (uint256) {
        if (user != owner()) {
            return 0;
        }
        return totalQueuedAssets;
    }

    /** Per-sleeve queued stake bucket for the vault operator (legacy per-address API). */
    function sleeveQueuedAssets(bytes32 wiringId, address user) public view returns (uint256) {
        if (user != owner()) {
            return 0;
        }
        return _sleeveQueued(wiringId);
    }

    function _stakeCheckpointsFor(bytes32 wiringId) internal view returns (VaultStorageTypes.StakeCheckpoint[] storage) {
        if (_isPrimarySleeve(wiringId)) {
            return _stakeCheckpoints;
        }
        return _sleeveStakeCheckpoints[wiringId];
    }

    function _getNextActivationEpochId(uint256 currentEpochId) internal pure returns (uint256) {
        if (currentEpochId == 0) {
            return 1;
        }
        return currentEpochId + 1;
    }

    function _registerPendingActivation(bytes32 wiringId, uint256 activationEpoch) internal {
        IEpochController ctrl = _sleeveController(wiringId);
        try ctrl.registerPendingActivation(activationEpoch) {} catch {}
    }

    function _clearPendingActivationIfEmpty(bytes32 wiringId) internal {
        if (_sleeveQueued(wiringId) == 0) {
            try _sleeveController(wiringId).clearPendingActivation() {} catch {}
        }
    }

    function _queueToSleeve(address user, bytes32 wiringId, uint256 assets) internal {
        if (!universeSleeves[wiringId].enabled) revert Vault__SleeveDisabled();
        if (_isPrimarySleeve(wiringId)) {
            _queueExistingDeposit(user, assets);
            return;
        }
        _refreshBuckets();
        _verifyAccountingInvariant();
        IEpochController sleeveCtrl = _sleeveController(wiringId);
        VaultLogic.QueueExistingDepositResult memory result = VaultLogic.queueExistingDepositDirect(
            user,
            assets,
            depositsPaused,
            vaultParams.minDeposit,
            sleeveLastActivatedEpochId[wiringId],
            userDepositsPool,
            activatedStakePool,
            sleeveTotalQueued[wiringId],
            wiringQueuedStake[wiringId],
            wiringActivatedStake[wiringId],
            sleeveQueuedActivationEpoch[wiringId],
            _sleeveGlobalReportingFlag(wiringId),
            _sleeveLastReported(wiringId),
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            sleeveCtrl,
            _sleeveQueuedAssets[wiringId],
            sleeveUserQueueForEpoch[wiringId],
            _stakeCheckpointsFor(wiringId)
        );
        userDepositsPool = result.userDepositsPool;
        activatedStakePool = result.activatedStakePool;
        sleeveTotalQueued[wiringId] = result.totalQueuedAssets;
        wiringQueuedStake[wiringId] = result.wiringQueuedStake;
        wiringActivatedStake[wiringId] = result.gv3ActivatedStake;
        sleeveQueuedActivationEpoch[wiringId] = result.queuedActivationEpoch;
        _setSleeveLastReported(wiringId, result.lastReportedActivatedStake);
        if (result.totalQueuedAssets == assets && sleeveQueuedActivationEpoch[wiringId] > 0) {
            _registerPendingActivation(wiringId, sleeveQueuedActivationEpoch[wiringId]);
        }
        _verifyAccountingInvariant();
    }

    function _queueExistingDeposit(address user, uint256 assets) internal {
        _refreshBuckets();
        _verifyAccountingInvariant();

        VaultLogic.QueueExistingDepositResult memory result = VaultSleeveLogic.queueExistingDepositPrimary(
            user,
            assets,
            depositsPaused,
            vaultParams.minDeposit,
            lastActivatedEpochId,
            userDepositsPool,
            activatedStakePool,
            totalQueuedAssets,
            wiringQueuedStake[defaultWiringId],
            wiringActivatedStake[defaultWiringId],
            queuedActivationEpoch,
            _globalReporting,
            _lastReportedActivatedStake,
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            epochController,
            _queuedAssets,
            userQueueForEpoch,
            _stakeCheckpoints
        );
        userDepositsPool = result.userDepositsPool;
        activatedStakePool = result.activatedStakePool;
        totalQueuedAssets = result.totalQueuedAssets;
        wiringQueuedStake[defaultWiringId] = result.wiringQueuedStake;
        wiringActivatedStake[defaultWiringId] = result.gv3ActivatedStake;
        queuedActivationEpoch = result.queuedActivationEpoch;
        _lastReportedActivatedStake = result.lastReportedActivatedStake;

        _verifyAccountingInvariant();
    }

    function _delegateSettleQueuedActivation() internal {
        address module = sleeveModule;
        if (module == address(0)) {
            return;
        }
        (bool ok, ) = module.delegatecall(abi.encodeWithSignature("settleQueuedActivation()"));
        require(ok, "Vault: settle failed");
    }

    uint256 internal constant ALLOCATION_BPS_DENOM = 10_000;

    function _enabledSleeveAllocationSum() internal view returns (uint256 sum) {
        return VaultSleeveLogic.enabledSleeveAllocationSum(sleeveIdList, universeSleeves, sleeveAllocationBps);
    }

    function _splitSleeveAllocationAmount(uint256 amount)
        internal
        view
        returns (bytes32[] memory wiringIds, uint256[] memory amounts)
    {
        return VaultSleeveLogic.splitSleeveAllocationAmount(
            amount,
            sleeveIdList,
            universeSleeves,
            sleeveAllocationBps
        );
    }

    function _tryApplySleeveAllocations(uint256 amount) internal {
        if (!autoQueueEnabled || amount == 0 || _anyMaturedUnsettledQueue()) {
            return;
        }
        _applySleeveAllocationsAmount(amount);
    }

    function _applySleeveAllocationsAmount(uint256 amount) internal {
        if (amount == 0 || _anyMaturedUnsettledQueue()) {
            return;
        }

        (bytes32[] memory wiringIds, uint256[] memory amounts) = _splitSleeveAllocationAmount(amount);
        if (wiringIds.length == 0) {
            return;
        }

        address vaultOwner = owner();
        uint256 len = wiringIds.length;
        for (uint256 i = 0; i < len; i++) {
            if (amounts[i] == 0) {
                continue;
            }
            _queueToSleeve(vaultOwner, wiringIds[i], amounts[i]);
        }
    }
}
