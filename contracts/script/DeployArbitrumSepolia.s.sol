// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {PriceOracle} from "../src/PriceOracle.sol";
import {WstETHPerpMarket} from "../src/WstETHPerpMarket.sol";
import {MockAggregator} from "../src/mocks/MockAggregator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockWETH} from "../src/mocks/MockWETH.sol";

/// @notice Arbitrum Sepolia (421614) deployment. The Arbitrum One token / Chainlink addresses do not exist on
///         Sepolia, so mock WETH, mock wstETH and mock Chainlink-compatible feeds are deployed.
///
/// forge script script/DeployArbitrumSepolia.s.sol --rpc-url arbitrum_sepolia --broadcast --private-key $DEPLOYER_PRIVATE_KEY
contract DeployArbitrumSepolia is Script {
    function run() external {
        require(block.chainid == 421614, "wrong chain: expected Arbitrum Sepolia 421614");
        address deployer = msg.sender;
        address keeper = vm.envOr("KEEPER_ADDRESS", deployer);
        uint256 staleness = vm.envOr("WSTETH_ETH_MAX_STALENESS", uint256(60));
        uint256 seedEth = vm.envOr("SEED_LIQUIDITY_ETH", uint256(0.02 ether));
        uint256 seedWsteth = vm.envOr("SEED_LIQUIDITY_WSTETH", uint256(1_000 ether));

        vm.startBroadcast();

        MockWETH weth = new MockWETH();
        MockERC20 wsteth = new MockERC20("Mock Wrapped liquid staked Ether 2.0", "wstETH");
        MockAggregator wstethFeed = new MockAggregator(deployer, 18, "WSTETH / ETH (mock)", 1.2505e18);
        MockAggregator ethUsdFeed = new MockAggregator(deployer, 8, "ETH / USD (mock)", 3_000e8);
        MockAggregator sequencerFeed = new MockAggregator(deployer, 0, "L2 Sequencer Uptime (mock)", 0);
        sequencerFeed.setRound(0, block.timestamp - 2 hours, block.timestamp - 2 hours);
        wstethFeed.setUpdater(keeper);
        ethUsdFeed.setUpdater(keeper);

        PriceOracle oracle = new PriceOracle(
            deployer,
            AggregatorV3Interface(address(wstethFeed)),
            AggregatorV3Interface(address(ethUsdFeed)),
            AggregatorV3Interface(address(sequencerFeed)),
            address(wsteth),
            staleness,
            1 days,
            3600
        );
        WstETHPerpMarket market = new WstETHPerpMarket(
            deployer,
            IWETH(address(weth)),
            IERC20(address(wsteth)),
            oracle,
            1_000 ether, // max OI per side (ETH notional)
            5_000, // net exposure <= 50% of pool value
            int256(0.0001e18), // 0.01% / 8h at 100% imbalance
            int256(0.000032e18) // ~3.5% / year staking drift compensation
        );

        // Seed LP liquidity
        oracle.update();
        if (seedEth > 0) market.depositLiquidityETH{value: seedEth}(0);
        if (seedWsteth > 0) {
            wsteth.mint(deployer, seedWsteth);
            wsteth.approve(address(market), seedWsteth);
            market.depositLiquidity(1, seedWsteth, 0);
        }

        vm.stopBroadcast();

        string memory k = "deployment";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "deployBlock", block.number);
        vm.serializeAddress(k, "weth", address(weth));
        vm.serializeAddress(k, "wsteth", address(wsteth));
        vm.serializeAddress(k, "wstethEthFeed", address(wstethFeed));
        vm.serializeAddress(k, "ethUsdFeed", address(ethUsdFeed));
        vm.serializeAddress(k, "sequencerUptimeFeed", address(sequencerFeed));
        vm.serializeAddress(k, "oracle", address(oracle));
        string memory json = vm.serializeAddress(k, "market", address(market));
        vm.writeJson(json, vm.envOr("DEPLOYMENT_FILE", string("./deployments/arbitrum-sepolia.json")));

        console2.log("WETH (mock)       ", address(weth));
        console2.log("wstETH (mock)     ", address(wsteth));
        console2.log("wstETH/ETH feed   ", address(wstethFeed));
        console2.log("ETH/USD feed      ", address(ethUsdFeed));
        console2.log("Sequencer feed    ", address(sequencerFeed));
        console2.log("PriceOracle       ", address(oracle));
        console2.log("WstETHPerpMarket  ", address(market));
    }
}
