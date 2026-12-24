// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title FeeRouter
 * @notice Shared fee leg dispatcher (burn / treasury / manager) to keep Vault bytecode lean.
 */
contract FeeRouter {
    using SafeERC20 for IERC20;

    function distribute(
        address token,
        address treasury,
        address manager,
        uint256 burnAmt,
        uint256 daoAmt,
        uint256 managerAmt
    ) external {
        if (burnAmt > 0) {
            ERC20Burnable(token).burn(burnAmt);
        }
        if (daoAmt > 0) {
            require(treasury != address(0), "FeeRouter: treasury");
            IERC20(token).safeTransfer(treasury, daoAmt);
        }
        if (managerAmt > 0 && manager != address(0)) {
            IERC20(token).safeTransfer(manager, managerAmt);
        }
    }
}
