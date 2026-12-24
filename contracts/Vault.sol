// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/IERC20MetadataUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/math/MathUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "./VaultStorageBase.sol";
import "./interfaces/IVault.sol";
import "./interfaces/IVaultFactory.sol";

/**
 * @title Vault (ERC-4626)
 * @notice ERC-4626 vault with epoch-based queued deposits and rewards reserve
 * @dev Sleeve-heavy entrypoints live in VaultSleeveModule and are reached via fallback delegatecall.
 */
contract Vault is VaultStorageBase {
    using SafeERC20 for IERC20;

    /**
     * @notice Initialize a freshly-deployed vault (BeaconProxy).
     * @dev Replaces the constructor so VaultFactory can deploy via BeaconProxy.
     */
    function initialize(
        IERC20Metadata asset_,
        address _epochController,
        address _rewardsPool,
        IVault.VaultParams memory _vaultParams,
        string memory _creatorLabel,
        string memory _shareSymbol,
        uint256 _vaultIdOneBased,
        address _factory
    ) external initializer {
        bool custodyMode = _epochController == address(0) && _rewardsPool == address(0);
        if (!custodyMode) {
            if (_epochController == address(0)) revert Vault__BadController();
            if (_rewardsPool == address(0)) revert Vault__BadRewardsPool();
        }
        if (_vaultIdOneBased == 0) revert Vault__BadVaultId();
        if (_factory == address(0)) revert Vault__BadFactory();

        __ERC20_init("", _shareSymbol);
        __ERC4626_init(IERC20Upgradeable(address(asset_)));
        __ReentrancyGuard_init();
        __Ownable_init();

        epochController = IEpochController(_epochController);
        rewardsPool = IRewardsPool(_rewardsPool);
        vaultParams = _vaultParams;
        entryManagerBps = _vaultParams.entryManagerBps;
        exitVaultBps = _vaultParams.exitVaultBps;
        exitVaultBpsMax = _vaultParams.exitVaultBps;
        injectionManagerBps = _vaultParams.injectionManagerBps;
        managementManagerBps = _vaultParams.managementManagerBps;
        feeRecipient = owner();
        vaultName = "";
        creatorLabel = _creatorLabel;
        vaultIdOneBased = _vaultIdOneBased;
        factory = _factory;
        rewardUnlockDuration = DEFAULT_REWARD_UNLOCK_DURATION;
        defaultWiringId = DEFAULT_WIRING_ID;

        IVaultFactory factoryRef = IVaultFactory(_factory);
        if (_vaultParams.entryManagerBps > factoryRef.maxEntryManagerBps()) revert Vault__EntryMgrFeeTooHigh();
        if (_vaultParams.exitVaultBps > factoryRef.maxExitVaultBps()) revert Vault__ExitVaultFeeTooHigh();
        if (_vaultParams.injectionManagerBps > factoryRef.maxInjectionManagerBps()) revert Vault__InjMgrFeeTooHigh();
        if (_vaultParams.managementManagerBps > factoryRef.maxManagementManagerBps()) revert Vault__MgmtMgrFeeTooHigh();

        emit VaultInitialized(address(this));
    }

    /// @notice Factory-only: bind the delegatecall sleeve module before initPrimarySleeve.
    function initSleeveModule(address module) external onlyFactory {
        if (module == address(0)) revert Vault__BadFactory();
        if (sleeveModule != address(0)) revert Vault__SleeveModuleAlreadySet();
        sleeveModule = module;
        emit SleeveModuleInitialized(module);
    }

    /// @notice Bind GV3 controller and rewards pool on a custody vault. Can be called once.
    function attachGv3Modules(address controller, address pool) external onlyOwner {
        if (address(epochController) != address(0) || address(rewardsPool) != address(0)) revert Vault__SleeveExists();
        if (controller == address(0) || pool == address(0)) revert Vault__BadController();
        epochController = IEpochController(controller);
        rewardsPool = IRewardsPool(pool);
        emit VaultInitialized(address(this));
    }

    function setEpochManager(address _epochManager) external onlyOwner {
        if (_epochManager == address(0)) revert Vault__BadEpochManager();
        epochManager = _epochManager;
        emit EpochManagerUpdated(_epochManager);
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

    function setRewardUnlockDuration(uint256 newDuration) external onlyOwner {
        if (newDuration < MIN_REWARD_UNLOCK_DURATION) revert Vault__UnlockTooShort();
        if (newDuration > MAX_REWARD_UNLOCK_DURATION) revert Vault__UnlockTooLong();
        uint256 oldDuration = rewardUnlockDuration;
        rewardUnlockDuration = newDuration;
        emit RewardUnlockDurationUpdated(oldDuration, newDuration);
    }

    function previewDeposit(uint256 assets) public view override returns (uint256) {
        if (!_feesEnabled()) {
            return super.previewDeposit(assets);
        }
        return VaultLogic.previewDepositShares(assets, true, factory, effectiveEntryManagerBps());
    }

    function previewRedeem(uint256 shares) public view override returns (uint256) {
        if (!_feesEnabled()) {
            return convertToAssets(shares);
        }
        return VaultLogic.previewRedeemAssets(shares, true, factory, exitVaultBps);
    }

    function previewWithdraw(uint256 assets) public view override returns (uint256) {
        if (!_feesEnabled()) {
            return super.previewWithdraw(assets);
        }
        return VaultLogic.previewWithdrawShares(assets, true, factory, exitVaultBps);
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (depositsPaused || !_depositsEnabled()) {
            return 0;
        }
        return type(uint256).max;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        if (maxDeposit(receiver) == 0) {
            return 0;
        }
        return type(uint256).max;
    }

    function _isWithdrawalLocked(address owner) internal view returns (bool) {
        uint256 depositEpochId = lastDepositEpoch[owner];
        if (depositEpochId == 0) {
            return false;
        }
        if (address(epochController) == address(0)) {
            return false;
        }
        return !epochController.isEpochClosed(depositEpochId);
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        if (_isWithdrawalLocked(owner)) {
            return 0;
        }
        return balanceOf(owner);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 redeemableShares = maxRedeem(owner);
        if (redeemableShares == 0) {
            return 0;
        }
        return convertToAssets(redeemableShares);
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (!_depositsEnabled()) revert Vault__NotApproved();
        VaultSleeveLogic.DepositFlowResult memory flow = VaultSleeveLogic.depositFlow(
            caller,
            receiver,
            assets,
            shares,
            depositsPaused,
            vaultParams.minDeposit,
            _depositsEnabled(),
            _feesEnabled(),
            factory,
            effectiveEntryManagerBps(),
            feeRecipient,
            totalFeesPaid,
            userDepositsPool,
            activatedStakePool,
            _queuedInAllSleeves(),
            rewardsReserve,
            streamLocked,
            streamEnd,
            streamLastCrystallized,
            epochController
        );
        totalFeesPaid = flow.deposited.totalFeesPaid;
        userDepositsPool = flow.deposited.userDepositsPool;
        rewardsReserve = flow.deposited.rewardsReserve;
        streamLocked = flow.deposited.stream.streamLocked;
        streamEnd = flow.deposited.stream.streamEnd;
        streamLastCrystallized = flow.deposited.stream.streamLastCrystallized;
        _mint(receiver, flow.deposited.netShares);
        lastDepositEpoch[receiver] = flow.currentEpochId;
        emit Deposit(caller, receiver, flow.deposited.netAssets, flow.deposited.netShares);
        _tryApplySleeveAllocations(flow.deposited.netAssets);
    }

    function _withdraw(address, address, address, uint256, uint256) internal pure override {
        assembly ("memory-safe") {
            revert(0, 0)
        }
    }

    function _convertToShares(uint256 assets, MathUpgradeable.Rounding rounding) internal view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            return assets;
        }
        return MathUpgradeable.mulDiv(assets, supply, totalAssets() + 1, rounding);
    }

    function getUserDepositsPool() external view returns (uint256) {
        return userDepositsPool;
    }

    function getActivatedStakePool() external view returns (uint256) {
        return activatedStakePool;
    }

    function getTotalQueuedAssets() external view returns (uint256) {
        return totalQueuedAssets;
    }

    function getActivatedStake() external view returns (uint256) {
        return activatedStakePool;
    }

    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256) {
        require(assets <= maxDeposit(receiver), "ERC4626: deposit more than max");
        uint256 shares = previewDeposit(assets);
        _deposit(_msgSender(), receiver, assets, shares);
        return shares;
    }

    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256) {
        require(shares <= maxMint(receiver), "ERC4626: mint more than max");
        uint256 assets = previewMint(shares);
        _deposit(_msgSender(), receiver, assets, shares);
        return assets;
    }

    function redeem(uint256 shares, address receiver, address owner) public override nonReentrant returns (uint256) {
        require(shares <= maxRedeem(owner), "ERC4626: redeem more than max");
        return _redeemShares(shares, receiver, owner, _msgSender());
    }

    function withdraw(uint256 assets, address receiver, address owner) public override nonReentrant returns (uint256) {
        require(assets <= maxWithdraw(owner), "ERC4626: withdraw more than max");
        uint256 shares = previewWithdraw(assets);
        _redeemShares(shares, receiver, owner, _msgSender());
        return shares;
    }

    function _redeemShares(
        uint256 shares,
        address receiver,
        address owner,
        address caller
    ) internal returns (uint256 assets) {
        address module = sleeveModule;
        if (module == address(0)) revert Vault__SleeveModuleNotSet();
        (bool ok, bytes memory ret) = module.delegatecall(
            abi.encodeWithSignature("redeemSharesInternal(uint256,address,address,address)", shares, receiver, owner, caller)
        );
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        return abi.decode(ret, (uint256));
    }

    function activateQueuedDeposit() external view {
        if (!epochController.isEpochActive(epochController.currentEpochId())) revert Vault__EpochOpen();
    }

    /// @notice Epoch-close hook. Custody and attached vaults ignore the call; balances are unchanged.
    function onEpochClose(uint256 /* epochId */) external {}

    function crystallizeStreamedRewards() external nonReentrant {
        uint256 poolBefore = userDepositsPool;
        _refreshBuckets();
        if (userDepositsPool > poolBefore) {
            _tryApplySleeveAllocations(userDepositsPool - poolBefore);
        }
        _verifyAccountingInvariant();
    }

    function setSleeveAllocations(bytes32[] calldata wiringIds, uint16[] calldata bps) external onlyOwner {
        VaultSleeveLogic.storeSleeveAllocations(wiringIds, bps, sleeveIdList, universeSleeves, sleeveAllocationBps);
        autoQueueEnabled = true;
        emit SleeveAllocationsUpdated(wiringIds, bps);
        emit AutoQueueEnabledUpdated(true);
    }

    function setAutoQueueEnabled(bool enabled) external onlyOwner {
        if (enabled && _enabledSleeveAllocationSum() != ALLOCATION_BPS_DENOM) {
            revert Vault__AllocationSumMismatch();
        }
        autoQueueEnabled = enabled;
        emit AutoQueueEnabledUpdated(enabled);
    }

    function applySleeveAllocations() external nonReentrant {
        if (_enabledSleeveAllocationSum() != ALLOCATION_BPS_DENOM) {
            revert Vault__AllocationSumMismatch();
        }
        _refreshBuckets();
        _applySleeveAllocationsAmount(userDepositsPool);
        _verifyAccountingInvariant();
    }

    function previewSleeveAllocation(uint256 amount)
        external
        view
        returns (bytes32[] memory wiringIds, uint256[] memory amounts)
    {
        return _splitSleeveAllocationAmount(amount);
    }

    function injectRewards(uint256 /* epochId */, uint256 /* amount */) external onlyOwner {
        assembly ("memory-safe") {
            revert(0, 0)
        }
    }

    function injectRewardsAfterWindow() external pure {
        assembly ("memory-safe") {
            revert(0, 0)
        }
    }

    function withdrawReserve(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert Vault__InvalidRecipient();
        if (amount == 0) revert Vault__AmountMustBePositive();

        _refreshBuckets();
        if (amount > rewardsReserve) revert Vault__InsufficientReserve();

        VaultLogic.StreamSnapshot memory stream = VaultLogic.adjustStreamForReserveWithdraw(
            amount,
            streamLocked,
            streamEnd,
            streamLastCrystallized
        );
        streamLocked = stream.streamLocked;
        streamEnd = stream.streamEnd;
        streamLastCrystallized = stream.streamLastCrystallized;

        rewardsReserve -= amount;
        IERC20(asset()).safeTransfer(to, amount);

        emit ReserveWithdrawn(epochController.currentEpochId(), to, amount);
    }

    /// @notice Recover a token that is not the vault asset. Owner only.
    function rescueToken(address token, address to, uint256 amount) external onlyOwner nonReentrant {
        if (token == asset()) revert Vault__CannotRescueAsset();
        if (to == address(0)) revert Vault__InvalidRecipient();
        if (amount == 0) revert Vault__AmountMustBePositive();
        IERC20(token).safeTransfer(to, amount);
    }

    function pauseDeposits() external onlyOwner {
        depositsPaused = true;
        emit DepositsPaused();
    }

    function resume() external onlyOwner {
        depositsPaused = false;
        emit DepositsResumed();
    }

    function updateVaultParams(IVault.VaultParams memory _vaultParams) external onlyOwner {
        IVaultFactory factoryRef = IVaultFactory(factory);
        if (_vaultParams.entryManagerBps > factoryRef.maxEntryManagerBps()) revert Vault__EntryMgrFeeTooHigh();
        if (_vaultParams.injectionManagerBps > factoryRef.maxInjectionManagerBps()) revert Vault__InjMgrFeeTooHigh();
        if (_vaultParams.managementManagerBps > factoryRef.maxManagementManagerBps()) revert Vault__MgmtMgrFeeTooHigh();
        if (_vaultParams.exitVaultBps > exitVaultBpsMax) revert Vault__ExitFeeIncrease();
        vaultParams = _vaultParams;
        entryManagerBps = _vaultParams.entryManagerBps;
        if (_vaultParams.exitVaultBps <= exitVaultBps) {
            exitVaultBps = _vaultParams.exitVaultBps;
        }
        injectionManagerBps = _vaultParams.injectionManagerBps;
        managementManagerBps = _vaultParams.managementManagerBps;
    }

    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        if (_feeRecipient == address(0)) revert Vault__InvalidFeeRecipient();
        feeRecipient = _feeRecipient;
        emit FeeRecipientUpdated(_feeRecipient);
    }

    function setAuthorizedQueueCaller(address caller, bool authorized) external onlyOwner {
        if (caller == address(0)) revert Vault__InvalidCaller();
        isAuthorizedQueueCaller[caller] = authorized;
        emit AuthorizedQueueCallerUpdated(caller, authorized);
    }

    function applyGovernanceName(string calldata governanceName) external {
        if (msg.sender != factory) revert Vault__OnlyFactory();
        if (bytes(governanceName).length > MAX_NAME_BYTES) revert Vault__NameTooLong();
        string memory oldName = vaultName;
        vaultName = governanceName;
        emit VaultNameUpdatedV2(address(this), oldName, governanceName);
    }

    function getVaultName() external view returns (string memory) {
        return vaultName;
    }

    function name() public view override(ERC20Upgradeable, IERC20MetadataUpgradeable) returns (string memory) {
        return VaultLogic.erc20DisplayName(vaultName, vaultIdOneBased);
    }

    /// @notice Vault owner or the creating factory may transfer vault ownership.
    function transferOwnership(address newOwner) public override {
        if (msg.sender != owner() && msg.sender != factory) revert Vault__NotAuthorized();
        if (newOwner == address(0)) revert Vault__InvalidRecipient();
        _transferOwnership(newOwner);
    }

    fallback() external {
        address module = sleeveModule;
        if (module == address(0)) revert Vault__SleeveModuleNotSet();
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), module, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 {
                revert(0, returndatasize())
            }
            default {
                return(0, returndatasize())
            }
        }
    }
}
