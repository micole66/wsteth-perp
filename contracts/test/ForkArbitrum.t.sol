// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MarketTestBase} from "./base/MarketTestBase.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {PriceOracle} from "../src/PriceOracle.sol";

/// @notice Full suite on an Arbitrum One fork with the real WETH, bridged wstETH and Chainlink feeds.
///         Price moves are simulated with vm.mockCall on the real feeds. The sequencer uptime feed is a mock
///         because its address was not part of the provided address list.
contract ForkArbitrumTest is MarketTestBase {
    address internal constant WSTETH = 0x5979D7b546E38E414F7E9822514be443A4800529;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant CL_WSTETH_ETH = 0xb523AE262D20A936BC152e6023996e46FDC2A95D;
    address internal constant CL_ETH_USD = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;

    uint80 internal wstRound;
    uint80 internal ethUsdRound;
    uint256 internal prevPrice;
    int256 internal realEthUsd;

    function _deployEnvironment() internal override {
        string memory rpc = vm.envOr("ARBITRUM_RPC_URL", string("https://arb1.arbitrum.io/rpc"));
        uint256 forkBlock = vm.envOr("FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);

        weth = IWETH(WETH);
        wsteth = IERC20(WSTETH);
        wstethFeed = AggregatorV3Interface(CL_WSTETH_ETH);
        ethUsdFeed = AggregatorV3Interface(CL_ETH_USD);

        int256 answer;
        (wstRound, answer,,,) = wstethFeed.latestRoundData();
        price = uint256(answer); // 18 decimals
        prevPrice = price;
        (ethUsdRound, realEthUsd,,,) = ethUsdFeed.latestRoundData();
        _pushPrice(price);
        _pushEthUsd();
    }

    function _pushPrice(uint256 p) internal override {
        uint80 prevRound = wstRound;
        wstRound++;
        vm.mockCall(
            CL_WSTETH_ETH,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(wstRound, int256(p), block.timestamp, block.timestamp, wstRound)
        );
        vm.mockCall(
            CL_WSTETH_ETH,
            abi.encodeWithSelector(AggregatorV3Interface.getRoundData.selector, prevRound),
            abi.encode(prevRound, int256(prevPrice), block.timestamp, block.timestamp, prevRound)
        );
        prevPrice = p;
    }

    function _pushEthUsd() internal override {
        ethUsdRound++;
        vm.mockCall(
            CL_ETH_USD,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(ethUsdRound, realEthUsd, block.timestamp, block.timestamp, ethUsdRound)
        );
    }

    function _dealWsteth(address to, uint256 amount) internal override {
        deal(WSTETH, to, amount);
    }

    /// @notice Sanity checks on the real, unmocked Arbitrum One feeds and tokens.
    function test_Fork_RealFeedsAndTokens() public {
        vm.clearMockedCalls();
        assertEq(wstethFeed.decimals(), 18);
        assertEq(ethUsdFeed.decimals(), 8);
        (, int256 ratio,, uint256 updatedAt,) = wstethFeed.latestRoundData();
        assertGt(ratio, 1e18); // wstETH is worth more than 1 ETH
        assertLt(ratio, 1.5e18);
        assertGt(updatedAt, 0);

        // The real wstETH/ETH feed has a 24h heartbeat: with 60s staleness it is (correctly) rejected,
        // with a 25h staleness it is accepted.
        PriceOracle prod = new PriceOracle(
            owner, wstethFeed, ethUsdFeed, AggregatorV3Interface(address(sequencerFeed)), WSTETH, 25 hours, 25 hours, 3600
        );
        assertEq(prod.peekPrice(), uint256(ratio));
        assertGt(prod.ethUsdPrice(), 100e18);
        assertEq(IERC20(WETH).balanceOf(address(market)) > 0, true);
    }
}
