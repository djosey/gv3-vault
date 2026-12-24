// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @dev Shared storage-shaped structs for Vault + VaultLogic (must preserve field order).
 */
library VaultStorageTypes {
    struct PendingOwnerFee {
        uint16 valueBps;
        uint256 effectiveEpoch;
    }

    struct StakeCheckpoint {
        uint256 epoch;
        uint256 stake;
    }

    /// @dev Per-universe sleeve binding inside a single Vault (see docs/universe-sleeves.md).
    struct UniverseSleeve {
        address epochController;
        address rewardsPool;
        string projectRoot;
        bool enabled;
    }
}
