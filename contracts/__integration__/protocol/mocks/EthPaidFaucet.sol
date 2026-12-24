// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/**
 * @title EthPaidFaucet
 * @notice Testnet: one GV3T drip per address; user pays `ethPrice` in native ETH (e.g. Hardhat ETH).
 * ETH is forwarded to `beneficiary` (typically deployer / treasury). Contract must be pre-funded with GV3T.
 */
contract EthPaidFaucet is ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable token;
    address public immutable beneficiary;
    uint256 public immutable dripAmount;
    uint256 public immutable ethPrice;

    mapping(address => bool) public claimed;

    event FaucetClaim(address indexed user, uint256 gv3tAmount, uint256 ethPaid);

    error AlreadyClaimed();
    error WrongEthAmount();
    error EthForwardFailed();

    constructor(IERC20 _token, address _beneficiary, uint256 _dripAmount, uint256 _ethPrice) {
        require(address(_token) != address(0), "EthPaidFaucet: bad token");
        require(_beneficiary != address(0), "EthPaidFaucet: bad beneficiary");
        require(_dripAmount > 0, "EthPaidFaucet: bad drip");
        token = _token;
        beneficiary = _beneficiary;
        dripAmount = _dripAmount;
        ethPrice = _ethPrice;
    }

    function claim() external payable nonReentrant {
        if (claimed[msg.sender]) revert AlreadyClaimed();
        if (msg.value != ethPrice) revert WrongEthAmount();
        claimed[msg.sender] = true;
        token.safeTransfer(msg.sender, dripAmount);
        (bool ok, ) = payable(beneficiary).call{value: msg.value}("");
        if (!ok) revert EthForwardFailed();
        emit FaucetClaim(msg.sender, dripAmount, msg.value);
    }
}
