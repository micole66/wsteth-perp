// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {WstETHPerpMarket} from "../../src/WstETHPerpMarket.sol";

/// @notice Opens ETH positions and tries to re-enter the market when it receives ETH.
contract ReentrancyAttacker {
    WstETHPerpMarket public immutable market;
    uint256 public targetId;
    uint8 public mode; // 0 = closePosition, 1 = liquidate, 2 = openPositionETH
    bool public reentered;

    constructor(WstETHPerpMarket market_) {
        market = market_;
    }

    function open(uint256 leverage) external payable returns (uint256) {
        return market.openPositionETH{value: msg.value}(true, leverage, type(uint256).max, block.timestamp, 0, 0);
    }

    function attack(uint256 closeId, uint256 targetId_, uint8 mode_) external {
        targetId = targetId_;
        mode = mode_;
        market.closePosition(closeId, 0, block.timestamp, true);
    }

    receive() external payable {
        if (msg.sender != address(market)) return;
        reentered = true;
        if (mode == 0) market.closePosition(targetId, 0, block.timestamp, true);
        else if (mode == 1) market.liquidate(targetId);
        else market.openPositionETH{value: msg.value}(true, 1, type(uint256).max, block.timestamp, 0, 0);
    }
}
