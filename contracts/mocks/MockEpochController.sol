// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IEpochController.sol";

/**
 * @notice Lightweight IEpochController for vault-only tests and audits.
 */
contract MockEpochController is IEpochController {
    uint256 public override currentEpochId = 1;
    uint256 public override lastFinalizedEpoch;
    address public override rankingSubmission;

    mapping(uint256 => bool) private _active;
    mapping(uint256 => bool) private _closed;
    mapping(uint256 => uint256) private _closedAt;
    mapping(address => bool) public override isRegistered;
    mapping(address => uint256) public override vaultRegistrationEpoch;

    mapping(address => uint256) public pendingActivationPinOf;

    function setCurrentEpochId(uint256 epochId) external {
        currentEpochId = epochId;
    }

    function setEpochActive(uint256 epochId, bool active) external {
        _active[epochId] = active;
    }

    function setEpochClosed(uint256 epochId, bool closed) external {
        _closed[epochId] = closed;
        if (closed && _closedAt[epochId] == 0) {
            _closedAt[epochId] = block.timestamp;
        }
    }

    function setRankingSubmission(address module) external {
        rankingSubmission = module;
    }

    function owner() external pure override returns (address) {
        return address(0);
    }

    function isEpochActive(uint256 epochId) external view override returns (bool) {
        return _active[epochId];
    }

    function isEpochClosed(uint256 epochId) external view override returns (bool) {
        return _closed[epochId];
    }

    function registerVault(address vault) external override {
        require(vault != address(0), "MockEpochController: invalid vault");
        require(!isRegistered[vault], "MockEpochController: already registered");
        isRegistered[vault] = true;
        vaultRegistrationEpoch[vault] = currentEpochId + 1;
    }

    function deregisterVault(address vault) external override {
        require(isRegistered[vault], "MockEpochController: not registered");
        isRegistered[vault] = false;
        if (pendingActivationPinOf[vault] != 0) {
            pendingActivationPinOf[vault] = 0;
        }
    }

    function registerPendingActivation(uint256 activationEpoch) external override {
        require(isRegistered[msg.sender], "MockEpochController: not registered");
        require(activationEpoch > 0, "MockEpochController: bad epoch");
        require(pendingActivationPinOf[msg.sender] == 0, "MockEpochController: already pending");
        pendingActivationPinOf[msg.sender] = activationEpoch;
    }

    function clearPendingActivation() external override {
        pendingActivationPinOf[msg.sender] = 0;
    }

    function recordVaultActivatedStakeDelta(
        uint256,
        uint256,
        uint256
    ) external pure override {
        // no-op for vault unit tests
    }

    function epochEndTime(uint256 epochId) external pure override returns (uint256) {
        return epochId * 1 days;
    }

    function epochClosedAt(uint256 epochId) external view override returns (uint256) {
        return _closedAt[epochId];
    }

    function getEpochIdAtTimestamp(uint256 timestamp) external pure override returns (uint256) {
        if (timestamp == 0) {
            return 0;
        }
        return timestamp / 1 days;
    }
}
