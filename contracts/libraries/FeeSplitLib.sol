// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

library FeeSplitLib {
    struct Split {
        uint256 burn;
        uint256 dao;
        uint256 manager;
        uint256 retained;
        uint256 net;
    }

    function computeFourLeg(
        uint256 gross,
        uint16 burnBps,
        uint16 daoBps,
        uint16 managerBps,
        uint16 retainedBps
    ) internal pure returns (Split memory s) {
        s.burn = (gross * burnBps) / 10000;
        s.dao = (gross * daoBps) / 10000;
        s.manager = (gross * managerBps) / 10000;
        s.retained = (gross * retainedBps) / 10000;
        s.net = gross - s.burn - s.dao - s.manager - s.retained;
    }
}
