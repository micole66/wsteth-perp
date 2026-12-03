// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "../src/interfaces/IWETH.sol";
import {AggregatorV3Interface} from "../src/interfaces/AggregatorV3Interface.sol";
import {IUniswapV3PoolOracle} from "../src/interfaces/IUniswapV3PoolOracle.sol";
import {PriceOracle} from "../src/PriceOracle.sol";
import {WstETHPerpMarket} from "../src/WstETHPerpMarket.sol";

/// @notice Arbitrum One (42161) deployment using only the addresses from the specification.
///         Required env:  SEQUENCER_UPTIME_FEED (Chainlink L2 Sequencer Uptime Feed for Arbitrum One - verify on
///                        docs.chain.link; not part of the provided address list so it must be supplied explicitly)
///         Optional env:  UNISWAP_V3_POOL (wstETH/WETH 0.01% pool, enables the sanity check / fallback),
///                        OWNER, WSTETH_ETH_MAX_STALENESS (default 25h, the feed heartbeat is 24h),
///                        ETH_USD_MAX_STALENESS, MAX_OI_PER_SIDE, MAX_NET_EXPOSURE_BPS
///
/// forge script script/DeployArbitrumOne.s.sol --rpc-url arbitrum --broadcast --verify --private-key $DEPLOYER_PRIVATE_KEY
contract DeployArbitrumOne is Script {
    address internal constant WSTETH = 0x5979D7b546E38E414F7E9822514be443A4800529;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant CL_WSTETH_ETH = 0xb523AE262D20A936BC152e6023996e46FDC2A95D;
    address internal constant CL_ETH_USD = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;

    function run() external {
        require(block.chainid == 42161, "wrong chain: expected Arbitrum One 42161");
        address sequencerFeed = vm.envAddress("SEQUENCER_UPTIME_FEED");
        address uniPool = vm.envOr("UNISWAP_V3_POOL", address(0));
        address owner = vm.envOr("OWNER", msg.sender);
        uint256 wstStaleness = vm.envOr("WSTETH_ETH_MAX_STALENESS", uint256(25 hours));
        uint256 ethUsdStaleness = vm.envOr("ETH_USD_MAX_STALENESS", uint256(25 hours));
        uint256 maxOi = vm.envOr("MAX_OI_PER_SIDE", uint256(100 ether));
        uint256 maxNetBps = vm.envOr("MAX_NET_EXPOSURE_BPS", uint256(3_000));

        // Sanity: the configured feeds must answer on this chain.
        require(AggregatorV3Interface(CL_WSTETH_ETH).decimals() == 18, "wstETH/ETH feed decimals");
        require(AggregatorV3Interface(CL_ETH_USD).decimals() == 8, "ETH/USD feed decimals");
        (, int256 seqAnswer,,,) = AggregatorV3Interface(sequencerFeed).latestRoundData();
        require(seqAnswer == 0 || seqAnswer == 1, "not a sequencer uptime feed");

        vm.startBroadcast();
        PriceOracle oracle = new PriceOracle(
            msg.sender,
            AggregatorV3Interface(CL_WSTETH_ETH),
            AggregatorV3Interface(CL_ETH_USD),
            AggregatorV3Interface(sequencerFeed),
            WSTETH,
            wstStaleness,
            ethUsdStaleness,
            3600
        );
        if (uniPool != address(0)) oracle.setUniswapPool(IUniswapV3PoolOracle(uniPool));
        WstETHPerpMarket market = new WstETHPerpMarket(
            owner, IWETH(WETH), IERC20(WSTETH), oracle, maxOi, maxNetBps, int256(0.0001e18), int256(0.000032e18)
        );
        if (owner != msg.sender) oracle.transferOwnership(owner); // Ownable2Step: owner must acceptOwnership()
        vm.stopBroadcast();

        console2.log("PriceOracle      ", address(oracle));
        console2.log("WstETHPerpMarket ", address(market));
    }
}
