// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Testnet token with a capped public faucet (Arbitrum Sepolia mock wstETH).
contract MockERC20 is ERC20 {
    uint256 public constant FAUCET_AMOUNT = 10 ether;

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function faucet() external {
        _mint(msg.sender, FAUCET_AMOUNT);
    }

    function mint(address to, uint256 amount) external {
        require(amount <= 1_000 ether, "MockERC20: max 1000");
        _mint(to, amount);
    }
}
