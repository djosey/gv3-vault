// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @dev External sleeve entrypoints routed through Vault fallback delegatecall.
 */
interface IVaultSleeveRouter {
    function initPrimarySleeve(bytes32 wiringId, string calldata projectRoot, address adapter) external;
    function registerWiring(bytes32 wiringId, address adapter) external;
    function joinUniverse(
        bytes32 wiringId,
        address controller,
        address pool,
        string calldata projectRoot,
        address adapter
    ) external;
    function bindAdditionalSleeve(
        bytes32 wiringId,
        address controller,
        address pool,
        string calldata projectRoot,
        address adapter
    ) external;
    function queueExistingDeposit(uint256 assets) external;
    function queueExistingDepositFor(address user, uint256 assets) external;
    function withdrawQueued(uint256 assets, address receiver) external;
    function withdrawQueuedFromSleeve(bytes32 wiringId, uint256 assets, address receiver) external;
    function withdrawActivatedStake(uint256 amount) external;
    function settleQueuedActivation() external;
    function settleSleeveQueuedActivation(bytes32 wiringId) external;
    function onRewardsReceived(uint256 epochId, uint256 amount) external;
    function onRewardsReceivedImmediate(uint256 epochId, uint256 amount) external;
    function accrueManagementFee(uint256 epochId) external;
    function scheduleOwnerFeeIncrease(uint8 kind, uint16 newBps) external;
    function setOwnerFeeDecrease(uint8 kind, uint16 newBps) external;
    function applyPendingOwnerFees() external;
}
