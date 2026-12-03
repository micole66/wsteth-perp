// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MarketTestBase} from "./base/MarketTestBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {MockAggregator} from "../src/mocks/MockAggregator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockWETH} from "../src/mocks/MockWETH.sol";

/// @notice Full suite against local mocks (same setup as the Arbitrum Sepolia deployment).
contract WstETHPerpMarketMockTest is MarketTestBase {
    MockAggregator internal mockWsteth;
    MockAggregator internal mockEthUsd;

    function _deployEnvironment() internal override {
        vm.warp(1_750_000_000);
        weth = IWETH(address(new MockWETH()));
        wsteth = IERC20(address(new MockERC20("Wrapped liquid staked Ether 2.0", "wstETH")));
        price = 1.2505e18;
        mockWsteth = new MockAggregator(address(this), 18, "WSTETH / ETH", int256(price));
        mockEthUsd = new MockAggregator(address(this), 8, "ETH / USD", 3_000e8);
        wstethFeed = AggregatorV3Interface(address(mockWsteth));
        ethUsdFeed = AggregatorV3Interface(address(mockEthUsd));
    }

    function _pushPrice(uint256 p) internal override {
        mockWsteth.setAnswer(int256(p));
    }

    function _pushEthUsd() internal override {
        mockEthUsd.setAnswer(3_000e8);
    }

    function _dealWsteth(address to, uint256 amount) internal override {
        deal(address(wsteth), to, amount, true);
    }
}
