// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IVault
 * @notice Interface for the vault contract managing deposits, withdrawals, and epochs
 */
interface IVault {
    struct Epoch {
        uint256 epochId;
        uint256 startTime;
        uint256 endTime;
        bool isActive;
        bool isClosed;
        uint256 totalActiveStake;
        uint256 rewardPot;
    }

    struct VaultParams {
        uint256 minDeposit;
        uint16 entryManagerBps;
        uint16 exitVaultBps;
        uint16 injectionManagerBps;
        uint16 managementManagerBps;
    }

    // Events matching actual Vault.sol implementation (V2 versions)
    event DepositQueuedV2(address indexed user, uint256 assets, uint256 queuedAssets);
    event DepositActivatedV2(address indexed user, uint256 assets, uint256 shares);
    event WithdrawalQueuedV2(address indexed user, uint256 amount);
    event EpochClosedV2(uint256 indexed epochId, uint256 totalAssets, uint256 rewardPot);
    event VaultNameUpdatedV2(address indexed vaultAddress, string oldName, string newName);
    event DepositsPaused();
    event DepositsResumed();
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
    event ReserveIncreased(uint256 indexed epochId, uint256 amountNet);
    event RewardsStreamScheduled(uint256 indexed epochId, uint256 amount, uint256 streamLocked, uint256 unlockEnd);
    event RewardsCrystallized(uint256 amount, uint256 streamLockedRemaining);
    event RewardUnlockDurationUpdated(uint256 oldDuration, uint256 newDuration);
    /** Legacy lump-inject event; new deploys stream on receipt instead. */
    event RewardsInjected(uint256 indexed epochId, uint256 amount);
    event ReserveWithdrawn(uint256 indexed epochId, address indexed to, uint256 amount);
    event FeeRecipientUpdated(address indexed newRecipient);

    // Hook methods called by EpochController and RewardsPool
    function onEpochClose(uint256 epochId) external;
    function onRewardsReceived(uint256 epochId, uint256 amount) external;
    function onRewardsReceivedImmediate(uint256 epochId, uint256 amount) external;

    // Phase 4a: global activated-stake accumulator sync (EpochController-only).
    // join returns the stake to add and its effective epoch; leave returns the stake to remove.
    function joinGlobalStakeAccounting() external returns (uint256 stake, uint256 effectiveEpoch);
    function leaveGlobalStakeAccounting() external returns (uint256 stake, uint256 effectiveEpoch);

    // Reward streaming (xERC4626-style linear vest from rewardsReserve → userDepositsPool)
    function rewardUnlockDuration() external view returns (uint256);
    function streamLocked() external view returns (uint256);
    function streamEnd() external view returns (uint256);
    function crystallizeStreamedRewards() external;
    function setRewardUnlockDuration(uint256 newDuration) external;

    // EIP-4626 share token naming (see docs/user-guide/VAULT_SHARE_NAMING.md)
    function creatorLabel() external view returns (string memory);
    function vaultIdOneBased() external view returns (uint256);
    function vaultName() external view returns (string memory);
    function applyGovernanceName(string calldata name) external;
}

