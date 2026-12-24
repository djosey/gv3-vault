// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import "@openzeppelin/contracts/utils/Strings.sol";
import "./Vault.sol";
import "./UniverseStackWiring.sol";
import "./interfaces/IVault.sol";
import "./interfaces/IVaultFactory.sol";
import "./interfaces/IVaultSleeveRouter.sol";
import "./interfaces/IEpochController.sol";
import "./interfaces/IRewardsPool.sol";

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

    function recordVault(address vault, address homeFactory) external;
    function universeCount() external view returns (uint256);
    function getUniverse(uint256 index) external view returns (UniverseEntry memory);
    function getUniverseById(string calldata universeId) external view returns (UniverseEntry memory);
    function authorizedFactories(address factory) external view returns (bool);
}

interface IVaultFactoryPeer {
    function registerExternalVault(address vaultAddress) external;
    function deregisterExternalVault(address vaultAddress) external;
}

/**
 * @title VaultFactory
 * @notice Factory contract for creating vaults (V-01)
 * @dev Implements multi-project vault creation as per use case V-01
 */

contract VaultFactory is Ownable, IVaultFactory {
    using SafeERC20 for IERC20;

    error InvalidEpochController();
    error InvalidRewardsPool();
    error InvalidGv3Modules();
    error Gv3ModulesNotAttached();
    error Gv3ModulesAlreadyAttached();
    error FeeTimelockUnavailable();
    error InvalidVaultBeacon();
    error WiringNotAuthorized();
    error WiringAlreadyRegistered();
    error InvalidWiringAdapter();
    error ProjectRootCannotBeEmpty();
    error NotVault();
    error VaultMustBePendingOrRemoved();
    error VaultNotApproved();
    error ArrayLengthMismatch();
    error InvalidTreasury();
    error InvalidFeeBps();
    error FeeIncreaseNotAllowed();
    error PendingFeeExists();
    error NoPendingFee();
    error NotAuthorized();
    error InvalidUniverseRegistry();
    error InvalidUniverse();

    uint256 public constant MAX_BPS = 10000;

    struct PendingProtocolFee {
        uint16 valueBps;
        uint256 effectiveEpoch;
    }

    enum ProtocolFeeKind {
        InjectionDao,
        InjectionBurn,
        MaxInjectionManager,
        ManagementDao,
        ManagementBurn,
        MaxManagementManager
    }

    event VaultCreated(
        uint256 indexed vaultId,
        address indexed vaultAddress,
        address indexed stakingToken,
        string projectRoot,
        string lockfileRelativePath,
        string creatorLabel,
        string shareSymbol
    );
    
    event VaultApproved(
        address indexed vaultAddress,
        uint256 indexed vaultId
    );
    
    event VaultRemoved(
        address indexed vaultAddress,
        uint256 indexed vaultId
    );

    // Global GV3 stack wired into integrated vault creates; optional at factory deploy.
    IEpochController public epochController;
    IRewardsPool public rewardsPool;
    // UpgradeableBeacon that every created vault proxies via BeaconProxy. Governance upgrades
    // implementation on the beacon; vault addresses and share tokens stay fixed.
    address public immutable vaultBeacon;

    /// @dev Allowlisted wiring adapters vaults may register (governance extensibility gate).
    mapping(address => bool) public authorizedWirings;

    /// @dev Shared delegatecall module for all vault proxies (storage lives on each vault).
    address public immutable vaultSleeveModule;

    /// @dev Default GV3 wiring adapter registered on every new vault at create time.
    address public immutable gv3Wiring;

    /// @dev Optional protocol registry for multi-universe sleeve binding.
    IUniverseRegistry public immutable universeRegistry;

    // Array of all created vaults
    Vault[] public vaults;
    mapping(address => uint256) private vaultIdPlusOne;

    // Address that created each vault (for governance UI / attribution)
    mapping(address => address) public vaultCreator;
    
    // Vault status tracking
    mapping(address => IVaultFactory.VaultStatus) public vaultStatus;

    struct VaultMetadata {
        address stakingToken;
        uint256 createdAt;
        string projectRoot;
        string lockfileRelativePath;
    }
    
    mapping(uint256 => VaultMetadata) private vaultMetadata;

    // Protocol fee configuration
    address public treasury;
    address public feeRouter;
    uint256 public creationFeeWei;
    uint16 public creationBurnBps;
    uint256 public feeIncreaseTimelockEpochs = 1;

    uint16 public entryDaoBps;
    uint16 public entryBurnBps;
    uint16 public maxEntryManagerBps;

    uint16 public exitDaoBps;
    uint16 public exitBurnBps;
    uint16 public maxExitVaultBps;

    uint16 public injectionDaoBps;
    uint16 public injectionBurnBps;
    uint16 public maxInjectionManagerBps;
    PendingProtocolFee public pendingInjectionDaoBps;
    PendingProtocolFee public pendingInjectionBurnBps;
    PendingProtocolFee public pendingMaxInjectionManagerBps;

    uint16 public managementDaoBps;
    uint16 public managementBurnBps;
    uint16 public maxManagementManagerBps;
    PendingProtocolFee public pendingManagementDaoBps;
    PendingProtocolFee public pendingManagementBurnBps;
    PendingProtocolFee public pendingMaxManagementManagerBps;

    event TreasuryUpdated(address indexed treasury);
    event CreationFeeUpdated(uint256 feeWei, uint16 burnBps);
    event ProtocolFeeLegsUpdated(string feeGroup);
    event ProtocolFeeDecreased(uint8 indexed kind, uint16 newBps);
    event ProtocolFeeIncreaseScheduled(uint8 indexed kind, uint16 newBps, uint256 effectiveEpoch);
    event CreationFeeCollected(address indexed creator, uint256 gross, uint256 burn, uint256 dao);
    event Gv3ModulesAttached(address indexed epochController, address indexed rewardsPool);

    constructor(
        address _epochController,
        address _rewardsPool,
        address _vaultBeacon,
        address _gv3Wiring,
        address _vaultSleeveModule,
        address _universeRegistry
    ) Ownable() {
        bool controllerZero = _epochController == address(0);
        bool poolZero = _rewardsPool == address(0);
        if (controllerZero != poolZero) revert InvalidGv3Modules();
        if (!controllerZero) {
            epochController = IEpochController(_epochController);
            rewardsPool = IRewardsPool(_rewardsPool);
        }
        if (_vaultBeacon == address(0)) revert InvalidVaultBeacon();
        if (_gv3Wiring == address(0)) revert InvalidWiringAdapter();
        if (_vaultSleeveModule == address(0)) revert InvalidWiringAdapter();
        vaultBeacon = _vaultBeacon;
        gv3Wiring = _gv3Wiring;
        vaultSleeveModule = _vaultSleeveModule;
        universeRegistry = IUniverseRegistry(_universeRegistry);
        authorizedWirings[_gv3Wiring] = true;
    }

    /// @notice Bind this factory to a GV3 epoch controller and rewards pool. Callable once after a zero-module deploy.
    function attachGv3Modules(address controller, address pool) external onlyOwner {
        if (controller == address(0) || pool == address(0)) revert InvalidGv3Modules();
        if (address(epochController) != address(0) || address(rewardsPool) != address(0)) revert Gv3ModulesAlreadyAttached();
        epochController = IEpochController(controller);
        rewardsPool = IRewardsPool(pool);
        emit Gv3ModulesAttached(controller, pool);
    }

    function setAuthorizedWiring(address adapter, bool allowed) external onlyOwner {
        authorizedWirings[adapter] = allowed;
    }

    /// @notice Governance registers an allowlisted wiring adapter on a vault.
    function registerVaultWiring(address vaultAddress, bytes32 wiringId, address adapter) external onlyOwner {
        if (!authorizedWirings[adapter]) revert WiringNotAuthorized();
        IVaultSleeveRouter(vaultAddress).registerWiring(wiringId, adapter);
    }

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert InvalidTreasury();
        treasury = _treasury;
        emit TreasuryUpdated(_treasury);
    }

    function setFeeRouter(address _feeRouter) external onlyOwner {
        if (_feeRouter == address(0)) revert InvalidTreasury();
        feeRouter = _feeRouter;
    }

    function setCreationFee(uint256 feeWei, uint16 burnBps) external onlyOwner {
        if (burnBps > MAX_BPS) revert InvalidFeeBps();
        creationFeeWei = feeWei;
        creationBurnBps = burnBps;
        emit CreationFeeUpdated(feeWei, burnBps);
    }

    function setFeeIncreaseTimelockEpochs(uint256 epochs) external onlyOwner {
        require(epochs > 0, "VaultFactory: timelock > 0");
        feeIncreaseTimelockEpochs = epochs;
    }

    function setEntryFeeLegs(uint16 daoBps, uint16 burnBps, uint16 maxManagerBps) external onlyOwner {
        _validateProtocolLegs(daoBps, burnBps, maxManagerBps);
        entryDaoBps = daoBps;
        entryBurnBps = burnBps;
        maxEntryManagerBps = maxManagerBps;
        emit ProtocolFeeLegsUpdated("entry");
    }

    function setExitFeeLegs(uint16 daoBps, uint16 burnBps, uint16 maxVaultBps) external onlyOwner {
        _validateProtocolLegs(daoBps, burnBps, maxVaultBps);
        exitDaoBps = daoBps;
        exitBurnBps = burnBps;
        maxExitVaultBps = maxVaultBps;
        emit ProtocolFeeLegsUpdated("exit");
    }

    function _clearPendingProtocol(PendingProtocolFee storage pending) internal {
        pending.valueBps = 0;
        pending.effectiveEpoch = 0;
    }

    function setInjectionFeeLegs(uint16 daoBps, uint16 burnBps, uint16 maxManagerBps) external onlyOwner {
        bool bootstrap = injectionDaoBps == 0 && injectionBurnBps == 0 && maxInjectionManagerBps == 0;
        if (!bootstrap && (daoBps > injectionDaoBps || burnBps > injectionBurnBps || maxManagerBps > maxInjectionManagerBps)) {
            revert FeeIncreaseNotAllowed();
        }
        _validateProtocolLegs(daoBps, burnBps, maxManagerBps);
        injectionDaoBps = daoBps;
        injectionBurnBps = burnBps;
        maxInjectionManagerBps = maxManagerBps;
        _clearPendingProtocol(pendingInjectionDaoBps);
        _clearPendingProtocol(pendingInjectionBurnBps);
        _clearPendingProtocol(pendingMaxInjectionManagerBps);
        emit ProtocolFeeLegsUpdated("injection");
    }

    function setManagementFeeLegs(uint16 daoBps, uint16 burnBps, uint16 maxManagerBps) external onlyOwner {
        bool bootstrap = managementDaoBps == 0 && managementBurnBps == 0 && maxManagementManagerBps == 0;
        if (!bootstrap && (daoBps > managementDaoBps || burnBps > managementBurnBps || maxManagerBps > maxManagementManagerBps)) {
            revert FeeIncreaseNotAllowed();
        }
        _validateProtocolLegs(daoBps, burnBps, maxManagerBps);
        managementDaoBps = daoBps;
        managementBurnBps = burnBps;
        maxManagementManagerBps = maxManagerBps;
        _clearPendingProtocol(pendingManagementDaoBps);
        _clearPendingProtocol(pendingManagementBurnBps);
        _clearPendingProtocol(pendingMaxManagementManagerBps);
        emit ProtocolFeeLegsUpdated("management");
    }

    function scheduleInjectionFeeIncrease(uint8 leg, uint16 newBps) external onlyOwner {
        _scheduleProtocolIncrease(leg, newBps);
    }

    function scheduleManagementFeeIncrease(uint8 leg, uint16 newBps) external onlyOwner {
        _scheduleProtocolIncrease(leg + 3, newBps);
    }

    function decreaseProtocolFee(uint8 kind, uint16 newBps) external onlyOwner {
        if (newBps > MAX_BPS) revert InvalidFeeBps();
        if (kind == uint8(ProtocolFeeKind.InjectionDao)) {
            if (newBps > injectionDaoBps) revert FeeIncreaseNotAllowed();
            injectionDaoBps = newBps;
            _clearPendingProtocol(pendingInjectionDaoBps);
        } else if (kind == uint8(ProtocolFeeKind.InjectionBurn)) {
            if (newBps > injectionBurnBps) revert FeeIncreaseNotAllowed();
            injectionBurnBps = newBps;
            _clearPendingProtocol(pendingInjectionBurnBps);
        } else if (kind == uint8(ProtocolFeeKind.MaxInjectionManager)) {
            if (newBps > maxInjectionManagerBps) revert FeeIncreaseNotAllowed();
            maxInjectionManagerBps = newBps;
            _clearPendingProtocol(pendingMaxInjectionManagerBps);
        } else if (kind == uint8(ProtocolFeeKind.ManagementDao)) {
            if (newBps > managementDaoBps) revert FeeIncreaseNotAllowed();
            managementDaoBps = newBps;
            _clearPendingProtocol(pendingManagementDaoBps);
        } else if (kind == uint8(ProtocolFeeKind.ManagementBurn)) {
            if (newBps > managementBurnBps) revert FeeIncreaseNotAllowed();
            managementBurnBps = newBps;
            _clearPendingProtocol(pendingManagementBurnBps);
        } else if (kind == uint8(ProtocolFeeKind.MaxManagementManager)) {
            if (newBps > maxManagementManagerBps) revert FeeIncreaseNotAllowed();
            maxManagementManagerBps = newBps;
            _clearPendingProtocol(pendingMaxManagementManagerBps);
        } else {
            revert InvalidFeeBps();
        }
        _validateGroupAfterDecrease(kind);
        emit ProtocolFeeDecreased(kind, newBps);
    }

    function effectiveEntryDaoBps() external view returns (uint16) { return entryDaoBps; }
    function effectiveEntryBurnBps() external view returns (uint16) { return entryBurnBps; }
    function effectiveExitDaoBps() external view returns (uint16) { return exitDaoBps; }
    function effectiveExitBurnBps() external view returns (uint16) { return exitBurnBps; }

    function effectiveInjectionDaoBps() external view returns (uint16) {
        return _effectivePending(injectionDaoBps, pendingInjectionDaoBps);
    }

    function effectiveInjectionBurnBps() external view returns (uint16) {
        return _effectivePending(injectionBurnBps, pendingInjectionBurnBps);
    }

    function effectiveMaxInjectionManagerBps() external view returns (uint16) {
        return _effectivePending(maxInjectionManagerBps, pendingMaxInjectionManagerBps);
    }

    function effectiveManagementDaoBps() external view returns (uint16) {
        return _effectivePending(managementDaoBps, pendingManagementDaoBps);
    }

    function effectiveManagementBurnBps() external view returns (uint16) {
        return _effectivePending(managementBurnBps, pendingManagementBurnBps);
    }

    function effectiveMaxManagementManagerBps() external view returns (uint16) {
        return _effectivePending(maxManagementManagerBps, pendingMaxManagementManagerBps);
    }

    function _validateProtocolLegs(uint16 daoBps, uint16 burnBps, uint16 ownerLegCap) internal pure {
        if (daoBps + burnBps + ownerLegCap > MAX_BPS) revert InvalidFeeBps();
    }

    function _validateGroupAfterDecrease(uint8 kind) internal view {
        if (kind <= uint8(ProtocolFeeKind.MaxInjectionManager)) {
            _validateProtocolLegs(injectionDaoBps, injectionBurnBps, maxInjectionManagerBps);
        } else {
            _validateProtocolLegs(managementDaoBps, managementBurnBps, maxManagementManagerBps);
        }
    }

    function _requireGv3Modules() internal view {
        if (address(epochController) == address(0) || address(rewardsPool) == address(0)) revert Gv3ModulesNotAttached();
    }

    function _epochClock() internal view returns (IEpochController) {
        IEpochController ctrl = epochController;
        if (address(ctrl) == address(0)) revert FeeTimelockUnavailable();
        return ctrl;
    }

    function _scheduleProtocolIncrease(uint8 kind, uint16 newBps) internal {
        if (newBps > MAX_BPS) revert InvalidFeeBps();
        uint256 effectiveEpoch = _epochClock().currentEpochId() + feeIncreaseTimelockEpochs;
        if (kind == uint8(ProtocolFeeKind.InjectionDao)) {
            if (newBps <= injectionDaoBps) revert FeeIncreaseNotAllowed();
            if (pendingInjectionDaoBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingInjectionDaoBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else if (kind == uint8(ProtocolFeeKind.InjectionBurn)) {
            if (newBps <= injectionBurnBps) revert FeeIncreaseNotAllowed();
            if (pendingInjectionBurnBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingInjectionBurnBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else if (kind == uint8(ProtocolFeeKind.MaxInjectionManager)) {
            if (newBps <= maxInjectionManagerBps) revert FeeIncreaseNotAllowed();
            if (pendingMaxInjectionManagerBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingMaxInjectionManagerBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else if (kind == uint8(ProtocolFeeKind.ManagementDao)) {
            if (newBps <= managementDaoBps) revert FeeIncreaseNotAllowed();
            if (pendingManagementDaoBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingManagementDaoBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else if (kind == uint8(ProtocolFeeKind.ManagementBurn)) {
            if (newBps <= managementBurnBps) revert FeeIncreaseNotAllowed();
            if (pendingManagementBurnBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingManagementBurnBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else if (kind == uint8(ProtocolFeeKind.MaxManagementManager)) {
            if (newBps <= maxManagementManagerBps) revert FeeIncreaseNotAllowed();
            if (pendingMaxManagementManagerBps.effectiveEpoch != 0) revert PendingFeeExists();
            pendingMaxManagementManagerBps = PendingProtocolFee(newBps, effectiveEpoch);
        } else {
            revert InvalidFeeBps();
        }
        emit ProtocolFeeIncreaseScheduled(kind, newBps, effectiveEpoch);
    }

    function applyPendingProtocolFees() external {
        injectionDaoBps = _applyPendingLeg(injectionDaoBps, pendingInjectionDaoBps);
        injectionBurnBps = _applyPendingLeg(injectionBurnBps, pendingInjectionBurnBps);
        maxInjectionManagerBps = _applyPendingLeg(maxInjectionManagerBps, pendingMaxInjectionManagerBps);
        managementDaoBps = _applyPendingLeg(managementDaoBps, pendingManagementDaoBps);
        managementBurnBps = _applyPendingLeg(managementBurnBps, pendingManagementBurnBps);
        maxManagementManagerBps = _applyPendingLeg(maxManagementManagerBps, pendingMaxManagementManagerBps);
    }

    function _applyPendingLeg(uint16 active, PendingProtocolFee storage pending) internal returns (uint16) {
        if (pending.effectiveEpoch == 0) return active;
        if (_epochClock().currentEpochId() < pending.effectiveEpoch) return active;
        uint16 value = pending.valueBps;
        _clearPendingProtocol(pending);
        return value;
    }

    function _effectivePending(uint16 active, PendingProtocolFee storage pending) internal view returns (uint16) {
        if (pending.effectiveEpoch == 0) return active;
        if (_epochClock().currentEpochId() >= pending.effectiveEpoch) return pending.valueBps;
        return active;
    }

    function _collectCreationFee(address token, address payer) internal {
        if (creationFeeWei == 0) return;
        IERC20(token).safeTransferFrom(payer, address(this), creationFeeWei);
        uint256 burnAmt = (creationFeeWei * creationBurnBps) / MAX_BPS;
        uint256 daoAmt = creationFeeWei - burnAmt;
        if (burnAmt > 0) {
            ERC20Burnable(token).burn(burnAmt);
        }
        if (daoAmt > 0) {
            require(treasury != address(0), "VaultFactory: treasury");
            IERC20(token).safeTransfer(treasury, daoAmt);
        }
        emit CreationFeeCollected(payer, creationFeeWei, burnAmt, daoAmt);
    }

    /**
     * @notice Create a new vault (V-01)
     * @param stakingToken Address of the ERC20 token used for staking
     * @param params Initial vault parameters
     * @param creatorLabel Creator-proposed label for governance review (not the ERC-20 name)
     * @return vault Address of the newly created vault
     */
    function createVault(
        address stakingToken,
        IVault.VaultParams memory params,
        string memory creatorLabel,
        string memory _projectRoot,
        string memory _lockfileRelativePath
    ) external returns (address vault) {
        return createVaultForUniverse(stakingToken, params, creatorLabel, _projectRoot, _lockfileRelativePath, "default");
    }

    function createCustodyVault(
        address stakingToken,
        IVault.VaultParams memory params,
        string memory creatorLabel,
        string memory _projectRoot,
        string memory _lockfileRelativePath
    ) external returns (address vault) {
        _validateVaultOwnerLegs(params);
        _collectCreationFee(stakingToken, msg.sender);

        uint256 vaultId = vaults.length;
        uint256 vaultIdOneBased = vaultId + 1;
        string memory shareSymbol = _shareSymbol(vaultIdOneBased);

        bytes memory initData = abi.encodeCall(
            Vault.initialize,
            (
                IERC20Metadata(stakingToken),
                address(0),
                address(0),
                params,
                creatorLabel,
                shareSymbol,
                vaultIdOneBased,
                address(this)
            )
        );
        vault = address(new BeaconProxy(vaultBeacon, initData));
        Vault newVault = Vault(vault);
        newVault.initSleeveModule(vaultSleeveModule);
        newVault.transferOwnership(msg.sender);

        vaults.push(newVault);
        vaultIdPlusOne[vault] = vaultIdOneBased;
        vaultCreator[vault] = msg.sender;
        vaultStatus[vault] = IVaultFactory.VaultStatus.Pending;
        vaultMetadata[vaultId] = VaultMetadata({
            stakingToken: stakingToken,
            createdAt: block.timestamp,
            projectRoot: _projectRoot,
            lockfileRelativePath: _lockfileRelativePath
        });

        if (bytes(_projectRoot).length == 0) revert ProjectRootCannotBeEmpty();
        emit VaultCreated(
            vaultId,
            vault,
            stakingToken,
            _projectRoot,
            _lockfileRelativePath,
            creatorLabel,
            shareSymbol
        );
        return vault;
    }

    function createVaultForUniverse(
        address stakingToken,
        IVault.VaultParams memory params,
        string memory creatorLabel,
        string memory _projectRoot,
        string memory _lockfileRelativePath,
        string memory universeId
    ) public returns (address vault) {
        _requireGv3Modules();
        _validateVaultOwnerLegs(params);
        _collectCreationFee(stakingToken, msg.sender);

        uint256 vaultId = vaults.length;
        uint256 vaultIdOneBased = vaultId + 1;
        string memory shareSymbol = _shareSymbol(vaultIdOneBased);

        bytes memory initData = abi.encodeCall(
            Vault.initialize,
            (
                IERC20Metadata(stakingToken),
                address(epochController),
                address(rewardsPool),
                params,
                creatorLabel,
                shareSymbol,
                vaultIdOneBased,
                address(this)
            )
        );
        vault = address(new BeaconProxy(vaultBeacon, initData));
        Vault newVault = Vault(vault);

        newVault.initSleeveModule(vaultSleeveModule);

        bytes32 wiringId = keccak256(abi.encodePacked("universe:", universeId));
        UniverseStackWiring sleeveWiring = new UniverseStackWiring(wiringId);
        IVaultSleeveRouter(vault).initPrimarySleeve(wiringId, _projectRoot, address(sleeveWiring));

        _bindRegistrySleeves(vault, universeId);

        // Authorize every registry stack's ranking module for atomic queue sweeps on submit.
        _authorizeAllRankingModules(newVault);

        newVault.transferOwnership(msg.sender);

        vaults.push(newVault);
        vaultIdPlusOne[vault] = vaultIdOneBased;
        vaultCreator[vault] = msg.sender;
        
        // Set initial status to Pending - vault must be approved before joining epochs
        vaultStatus[vault] = IVaultFactory.VaultStatus.Pending;
        
        vaultMetadata[vaultId] = VaultMetadata({
            stakingToken: stakingToken,
            createdAt: block.timestamp,
            projectRoot: _projectRoot,
            lockfileRelativePath: _lockfileRelativePath
        });
        
        // Vault is created but NOT auto-registered with EpochController
        // Governance must explicitly approve the vault via approveVault()
        // Pending vaults cannot receive deposits until approved; approved vaults join epochs on approval
        if (bytes(_projectRoot).length == 0) revert ProjectRootCannotBeEmpty();
        emit VaultCreated(
            vaultId,
            vault,
            stakingToken,
            _projectRoot,
            _lockfileRelativePath,
            creatorLabel,
            shareSymbol
        );
        return vault;
    }

    function _validateVaultOwnerLegs(IVault.VaultParams memory params) internal view {
        if (params.entryManagerBps > maxEntryManagerBps) revert InvalidFeeBps();
        if (params.exitVaultBps > maxExitVaultBps) revert InvalidFeeBps();
        if (params.injectionManagerBps > maxInjectionManagerBps) revert InvalidFeeBps();
        if (params.managementManagerBps > maxManagementManagerBps) revert InvalidFeeBps();
        _validateProtocolLegs(entryDaoBps, entryBurnBps, params.entryManagerBps);
        _validateProtocolLegs(exitDaoBps, exitBurnBps, params.exitVaultBps);
        _validateProtocolLegs(injectionDaoBps, injectionBurnBps, params.injectionManagerBps);
        _validateProtocolLegs(managementDaoBps, managementBurnBps, params.managementManagerBps);
    }

    function _shareSymbol(uint256 vaultIdOneBased) internal pure returns (string memory) {
        return string(abi.encodePacked("GV3V", _formatVaultIdDigits(vaultIdOneBased)));
    }

    function _formatVaultIdDigits(uint256 vaultIdOneBased) internal pure returns (string memory) {
        if (vaultIdOneBased < 10) {
            return string(abi.encodePacked("00", Strings.toString(vaultIdOneBased)));
        }
        if (vaultIdOneBased < 100) {
            return string(abi.encodePacked("0", Strings.toString(vaultIdOneBased)));
        }
        return Strings.toString(vaultIdOneBased);
    }

    /**
     * @notice Get the number of vaults created
     * @return count Number of vaults
     */
    function getVaultCount() external view returns (uint256) {
        return vaults.length;
    }

    /**
     * @notice Transfer ownership of a vault to a new owner
     * @dev Only works for vaults created by this factory. Only factory owner can call this.
     * @param vaultAddress Address of the vault
     * @param newOwner Address of the new owner
     */
    function transferVaultOwnership(address vaultAddress, address newOwner) external onlyOwner {
        Vault vault = Vault(vaultAddress);
        _getVaultIdOrRevert(vaultAddress);
        vault.transferOwnership(newOwner);
    }
    
    /**
     * @notice Approve a pending or removed vault and register it with EpochController
     * @dev Only owner (governance) can approve vaults. Approved vaults will join the next epoch.
     *      Can approve both Pending vaults (new) and Removed vaults (re-approval).
     * @param vaultAddress Address of the vault to approve
     */
    function approveVault(address vaultAddress) external onlyOwner {
        _approveVault(vaultAddress);
    }

    /**
     * @notice Approve a pending/removed vault and set its governance-moderated public name in one tx.
     * @dev Only owner (governance). Sets the public `vaultName` (accept the creator's proposal or override).
     *      The creator can never set this name themselves.
     * @param vaultAddress Address of the vault to approve
     * @param name Governance-approved public display name
     */
    function approveVaultWithName(address vaultAddress, string calldata name) external onlyOwner {
        _approveVault(vaultAddress);
        Vault(vaultAddress).applyGovernanceName(name);
    }

    /**
     * @notice Approve multiple pending/removed vaults and set governance names in one transaction.
     * @dev Only owner (governance). Array lengths must match.
     */
    function approveVaultsWithNames(
        address[] calldata vaultAddresses,
        string[] calldata names
    ) external onlyOwner {
        if (vaultAddresses.length != names.length) revert ArrayLengthMismatch();
        for (uint256 i = 0; i < vaultAddresses.length; i++) {
            _approveVault(vaultAddresses[i]);
            Vault(vaultAddresses[i]).applyGovernanceName(names[i]);
        }
    }

    /**
     * @notice Set (or rename) the governance-moderated public name of an existing vault at any time.
     * @dev Only owner (governance). Naming authority is decoupled from vault ownership.
     * @param vaultAddress Address of the vault
     * @param name New governance-approved public display name
     */
    function setVaultName(address vaultAddress, string calldata name) external onlyOwner {
        _getVaultIdOrRevert(vaultAddress);
        Vault(vaultAddress).applyGovernanceName(name);
    }

    /**
     * @notice Register a vault created on another stack so it can stake on this stack's epochs.
     * @dev Callable by governance or a peer factory authorized in UniverseRegistry.
     */
    function registerExternalVault(address vaultAddress) external {
        _requireGv3Modules();
        if (msg.sender != owner()) {
            if (address(universeRegistry) == address(0) || !universeRegistry.authorizedFactories(msg.sender)) {
                revert NotAuthorized();
            }
        }
        if (!epochController.isRegistered(vaultAddress)) {
            epochController.registerVault(vaultAddress);
        }
    }

    /**
     * @notice Deregister a vault created on another stack from this stack's epoch controller.
     * @dev Callable by governance or a peer factory authorized in UniverseRegistry (mirror of registerExternalVault).
     */
    function deregisterExternalVault(address vaultAddress) external {
        _requireGv3Modules();
        if (msg.sender != owner()) {
            if (address(universeRegistry) == address(0) || !universeRegistry.authorizedFactories(msg.sender)) {
                revert NotAuthorized();
            }
        }
        if (epochController.isRegistered(vaultAddress)) {
            epochController.deregisterVault(vaultAddress);
        }
    }

    /**
     * @notice Bind a vault to a registry universe sleeve and register on that stack's epoch controller.
     * @dev Callable by governance or UniverseRegistry during migration batches.
     */
    function migrateVaultToUniverse(address vaultAddress, string calldata universeId) external {
        if (msg.sender != owner() && msg.sender != address(universeRegistry)) revert NotAuthorized();
        if (Vault(vaultAddress).factory() != address(this)) revert NotVault();

        IUniverseRegistry reg = universeRegistry;
        if (address(reg) == address(0)) revert InvalidUniverseRegistry();

        IUniverseRegistry.UniverseEntry memory entry = reg.getUniverseById(universeId);
        if (!entry.enabled) revert InvalidUniverse();

        if (_sleeveControllerBound(vaultAddress, entry.wiringId) == address(0)) {
            UniverseStackWiring sleeveWiring = new UniverseStackWiring(entry.wiringId);
            IVaultSleeveRouter(vaultAddress).bindAdditionalSleeve(
                entry.wiringId,
                entry.epochController,
                entry.rewardsPool,
                entry.projectRoot,
                address(sleeveWiring)
            );
        }

        if (entry.vaultFactory != address(this)) {
            IVaultFactoryPeer(entry.vaultFactory).registerExternalVault(vaultAddress);
        } else {
            _requireGv3Modules();
            if (!epochController.isRegistered(vaultAddress)) {
                epochController.registerVault(vaultAddress);
            }
        }
    }

    function _authorizeAllRankingModules(Vault newVault) internal {
        IUniverseRegistry reg = universeRegistry;
        if (address(reg) == address(0)) {
            _requireGv3Modules();
            _authorizeRankingModule(newVault, address(epochController.rankingSubmission()));
            return;
        }

        uint256 n = reg.universeCount();
        for (uint256 i = 0; i < n; i++) {
            IUniverseRegistry.UniverseEntry memory entry = reg.getUniverse(i);
            if (!entry.enabled) continue;
            IEpochController ctrl = IEpochController(entry.epochController);
            _authorizeRankingModule(newVault, address(ctrl.rankingSubmission()));
        }
    }

    function _authorizeRankingModule(Vault newVault, address rankingModule) internal {
        if (rankingModule != address(0)) {
            newVault.setAuthorizedQueueCaller(rankingModule, true);
        }
    }

    function _bindRegistrySleeves(address vault, string memory homeUniverseId) internal {
        IUniverseRegistry reg = universeRegistry;
        if (address(reg) == address(0)) return;

        bytes32 homeHash = keccak256(bytes(homeUniverseId));
        uint256 n = reg.universeCount();
        for (uint256 i = 0; i < n; i++) {
            IUniverseRegistry.UniverseEntry memory entry = reg.getUniverse(i);
            if (!entry.enabled) continue;
            if (keccak256(bytes(entry.universeId)) == homeHash) continue;
            if (_sleeveControllerBound(vault, entry.wiringId) != address(0)) continue;

            UniverseStackWiring sleeveWiring = new UniverseStackWiring(entry.wiringId);
            IVaultSleeveRouter(vault).bindAdditionalSleeve(
                entry.wiringId,
                entry.epochController,
                entry.rewardsPool,
                entry.projectRoot,
                address(sleeveWiring)
            );
        }

        reg.recordVault(vault, address(this));
    }

    function _registerVaultOnAllForeignStacks(address vaultAddress) internal {
        IUniverseRegistry reg = universeRegistry;
        if (address(reg) == address(0)) return;

        uint256 n = reg.universeCount();
        for (uint256 i = 0; i < n; i++) {
            IUniverseRegistry.UniverseEntry memory entry = reg.getUniverse(i);
            if (!entry.enabled) continue;
            if (entry.vaultFactory == address(this)) continue;
            IVaultFactoryPeer(entry.vaultFactory).registerExternalVault(vaultAddress);
        }
    }

    function _deregisterVaultOnAllForeignStacks(address vaultAddress) internal {
        IUniverseRegistry reg = universeRegistry;
        if (address(reg) == address(0)) return;

        uint256 n = reg.universeCount();
        for (uint256 i = 0; i < n; i++) {
            IUniverseRegistry.UniverseEntry memory entry = reg.getUniverse(i);
            if (!entry.enabled) continue;
            if (entry.vaultFactory == address(this)) continue;
            IVaultFactoryPeer(entry.vaultFactory).deregisterExternalVault(vaultAddress);
        }
    }

    function _approveVault(address vaultAddress) internal {
        uint256 vaultId = _getVaultIdOrRevert(vaultAddress);
        if (vaultStatus[vaultAddress] != IVaultFactory.VaultStatus.Pending && vaultStatus[vaultAddress] != IVaultFactory.VaultStatus.Removed) {
            revert VaultMustBePendingOrRemoved();
        }
        
        // Only register if not already registered (allows re-approval of removed vaults)
        // EpochController.registerVault will revert if already registered, so check first
        bool custodyVault = address(Vault(vaultAddress).epochController()) == address(0);
        if (!custodyVault) {
            _requireGv3Modules();
            bool alreadyRegistered = epochController.isRegistered(vaultAddress);
            if (!alreadyRegistered) {
                // Register vault with EpochController
                // The vault will join the next epoch when it starts, not the current one
                epochController.registerVault(vaultAddress);
            }
        }
        
        // Update status
        vaultStatus[vaultAddress] = IVaultFactory.VaultStatus.Approved;

        _registerVaultOnAllForeignStacks(vaultAddress);
        
        emit VaultApproved(vaultAddress, vaultId);
    }
    
    /**
     * @notice Remove an approved vault from EpochController
     * @dev Only owner (governance) can remove vaults. Deposits remain withdrawable.
     * @param vaultAddress Address of the vault to remove
     */
    function removeVault(address vaultAddress) external onlyOwner {
        uint256 vaultId = _getVaultIdOrRevert(vaultAddress);
        if (vaultStatus[vaultAddress] != IVaultFactory.VaultStatus.Approved) revert VaultNotApproved();

        bool custodyVault = address(Vault(vaultAddress).epochController()) == address(0);
        if (!custodyVault) {
            _requireGv3Modules();
            epochController.deregisterVault(vaultAddress);
        }

        _deregisterVaultOnAllForeignStacks(vaultAddress);

        // Update status
        vaultStatus[vaultAddress] = IVaultFactory.VaultStatus.Removed;
        
        emit VaultRemoved(vaultAddress, vaultId);
    }
    
    function getVaultProjectRoot(address vaultAddress) public view returns (string memory) {
        return vaultMetadata[_getVaultIdOrRevert(vaultAddress)].projectRoot;
    }

    /// @notice Lockfile path relative to project root; empty = off-chain default (package-lock.json at root).
    function getVaultLockfileRelativePath(address vaultAddress) public view returns (string memory) {
        return vaultMetadata[_getVaultIdOrRevert(vaultAddress)].lockfileRelativePath;
    }
    
    function _getVaultIdOrRevert(address vaultAddress) internal view returns (uint256) {
        uint256 idPlusOne = vaultIdPlusOne[vaultAddress];
        if (idPlusOne == 0) revert NotVault();
        return idPlusOne - 1;
    }

    function _sleeveControllerBound(address vault, bytes32 wiringId) internal view returns (address controller) {
        (controller,,,) = Vault(vault).universeSleeves(wiringId);
    }
}

