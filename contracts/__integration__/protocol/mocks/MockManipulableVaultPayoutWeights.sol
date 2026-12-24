// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IVaultPayoutWeights.sol";

/**
 * @title MockManipulableVaultPayoutWeights
 * @notice Test-only weights source whose frozen event-weight total and per-vault live
 *         vote weight can be set independently. Used to reproduce VULN-087: the risk
 *         pull path freezes `eventWeightTotal` at enable but reads `voteWeight` live at
 *         claim, so a live weight that exceeds the frozen total would over-draw the
 *         commingled balance unless `claimRiskEventShare` enforces a per-event cap.
 */
contract MockManipulableVaultPayoutWeights is IVaultPayoutWeights {
    uint256 public eventWeightTotal;
    mapping(address => uint256) public voteWeight;

    function setEventWeightTotal(uint256 total) external {
        eventWeightTotal = total;
    }

    function setVaultVoteWeight(address vault, uint256 weight) external {
        voteWeight[vault] = weight;
    }

    function getEventWeightTotal(address, uint256, uint256) external view returns (uint256) {
        return eventWeightTotal;
    }

    function getVaultVoteWeight(address, uint256, uint256, address vault)
        external
        view
        returns (uint256)
    {
        return voteWeight[vault];
    }
}
