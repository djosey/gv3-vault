// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title MockStagedRevertVault
 * @notice Test-only stand-in that passes the ranking staging stake checks at submit time
 *         but can be toggled to revert its external reads afterward. Used to reproduce
 *         VULN-089: the legacy owner `syncEpoch` -> `_applyStagedSubmissions` path read
 *         `activatedStakePool()` / `owner()` / `queuedAssets()` without try/catch, so one
 *         reverting staged vault could brick the whole drain (DoS).
 */
contract MockStagedRevertVault {
    address public owner;
    uint256 public activatedStake;
    bool public reverting;

    constructor(address _owner, uint256 _stake) {
        owner = _owner;
        activatedStake = _stake;
    }

    function setReverting(bool r) external {
        reverting = r;
    }

    function activatedStakePool() external view returns (uint256) {
        require(!reverting, "MockStagedRevertVault: boom");
        return activatedStake;
    }

    function queuedAssets(address) external view returns (uint256) {
        require(!reverting, "MockStagedRevertVault: boom");
        return 0;
    }

    function controllerToSleeve(address) external pure returns (bytes32) {
        return bytes32(uint256(1));
    }

    function defaultWiringId() external pure returns (bytes32) {
        return bytes32(uint256(1));
    }

    function sleeveQueuedAssets(bytes32, address) external view returns (uint256) {
        require(!reverting, "MockStagedRevertVault: boom");
        return 0;
    }

    function wiringActivatedStake(bytes32) external view returns (uint256) {
        require(!reverting, "MockStagedRevertVault: boom");
        return activatedStake;
    }

    function queueToSleeveFor(address, bytes32, uint256) external {
        // no-op for staging tests
    }
}
