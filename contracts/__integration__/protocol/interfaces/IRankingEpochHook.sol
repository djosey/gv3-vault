// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title IRankingEpochHook
 * @notice Minimal surface `EpochController` calls on each epoch transition.
 * @dev Both star-ranked (`RankingSubmission`) and compact ranking modules implement this.
 */
interface IRankingEpochHook {
    function onEpochStart(uint256 epochId) external;
}
