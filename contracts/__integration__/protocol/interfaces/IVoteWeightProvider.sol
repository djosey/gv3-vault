// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IVoteWeightProvider {
    function getVoteWeight(
        uint256 epochId,
        address vault,
        uint256[] calldata projectIndices
    ) external view returns (uint256 weight, uint16 fBps);
}
