// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH} from "../../src/interfaces/IWETH.sol";
import {AggregatorV3Interface} from "../../src/interfaces/AggregatorV3Interface.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {WstETHPerpMarket} from "../../src/WstETHPerpMarket.sol";
import {MockAggregator} from "../../src/mocks/MockAggregator.sol";
import {MockUniswapV3Pool} from "../../src/mocks/MockUniswapV3Pool.sol";
import {IUniswapV3PoolOracle} from "../../src/interfaces/IUniswapV3PoolOracle.sol";
import {ReentrancyAttacker} from "../utils/ReentrancyAttacker.sol";

/// @notice Shared test-suite. Concrete suites provide the environment (mocks or Arbitrum One fork).
abstract contract MarketTestBase is Test {
    uint256 internal constant STALENESS = 60; // spec: block if no update for more than 60s
    uint256 internal constant BREAKER_COOLDOWN = 3600;

    IWETH internal weth;
    IERC20 internal wsteth;
    AggregatorV3Interface internal wstethFeed;
    AggregatorV3Interface internal ethUsdFeed;
    MockAggregator internal sequencerFeed;
    PriceOracle internal oracle;
    WstETHPerpMarket internal market;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");
    address internal lp = makeAddr("lp");

    uint256 internal price; // current wstETH/ETH price (1e18)

    // ---- environment hooks ----
    function _deployEnvironment() internal virtual;
    function _pushPrice(uint256 p) internal virtual;
    function _pushEthUsd() internal virtual;
    function _dealWsteth(address to, uint256 amount) internal virtual;

    function setUp() public virtual {
        _deployEnvironment();
        sequencerFeed = new MockAggregator(address(this), 0, "L2 Sequencer Uptime Status Feed", 0);
        sequencerFeed.setRound(0, block.timestamp - 7200, block.timestamp - 7200);

        oracle = new PriceOracle(
            owner, wstethFeed, ethUsdFeed, AggregatorV3Interface(address(sequencerFeed)), address(wsteth), STALENESS, STALENESS, BREAKER_COOLDOWN
        );
        market = new WstETHPerpMarket(
            owner, weth, wsteth, oracle, 10_000 ether, 5_000, int256(0.0001e18), int256(0.000032e18)
        );

        _dealWeth(lp, 1_000 ether);
        _dealWsteth(lp, 100 ether);
        vm.startPrank(lp);
        IERC20(address(weth)).approve(address(market), type(uint256).max);
        wsteth.approve(address(market), type(uint256).max);
        market.depositLiquidity(0, 1_000 ether, 0);
        market.depositLiquidity(1, 100 ether, 0);
        vm.stopPrank();

        for (uint256 i = 0; i < 3; ++i) {
            address u = i == 0 ? alice : i == 1 ? bob : keeper;
            vm.etch(u, ""); // on the fork these labelled addresses may carry code (e.g. EIP-7702 delegations)
            _dealWeth(u, 100 ether);
            _dealWsteth(u, 100 ether);
            vm.startPrank(u);
            IERC20(address(weth)).approve(address(market), type(uint256).max);
            wsteth.approve(address(market), type(uint256).max);
            vm.stopPrank();
            vm.deal(u, 100 ether);
        }
    }

    // ---- helpers ----
    function _dealWeth(address to, uint256 amount) internal {
        vm.deal(address(this), amount);
        weth.deposit{value: amount}();
        IERC20(address(weth)).transfer(to, amount);
    }

    function _setPrice(uint256 p) internal {
        price = p;
        _pushPrice(p);
        _pushEthUsd();
    }

    /// @dev Advances time keeping feeds fresh (re-pushes the same price).
    function _skip(uint256 dt) internal {
        uint256 step = 50;
        uint256 done;
        while (done < dt) {
            uint256 s = dt - done < step ? dt - done : step;
            vm.warp(block.timestamp + s);
            vm.roll(block.number + 1);
            _pushPrice(price);
            _pushEthUsd();
            oracle.update();
            done += s;
        }
    }

    /// @dev Moves the price and lets the 5-minute TWAP converge to it.
    function _moveAndSettle(uint256 p) internal {
        vm.warp(block.timestamp + 1);
        _setPrice(p);
        oracle.update();
        _skip(301);
    }

    function _bps(uint256 p, int256 deltaBpsTimes100) internal pure returns (uint256) {
        // deltaBpsTimes100: 1 = 0.0001%
        return uint256(int256(p) + (int256(p) * deltaBpsTimes100) / 1_000_000);
    }

    function _open(address user, uint8 token, uint256 collateral, bool isLong, uint256 lev)
        internal
        returns (uint256 id)
    {
        vm.prank(user);
        id = market.openPosition(
            WstETHPerpMarket.OpenParams({
                collateralToken: token,
                collateralAmount: collateral,
                isLong: isLong,
                leverage: lev,
                acceptablePrice: isLong ? type(uint256).max : 0,
                deadline: block.timestamp,
                stopLoss: 0,
                takeProfit: 0
            })
        );
    }

    function _close(address user, uint256 id) internal {
        WstETHPerpMarket.Position memory pos = market.getPosition(id);
        vm.prank(user);
        market.closePosition(id, pos.isLong ? 0 : type(uint256).max, block.timestamp, false);
    }

    function _wethBal(address a) internal view returns (uint256) {
        return IERC20(address(weth)).balanceOf(a);
    }

    function _assertSolvent() internal view {
        assertEq(
            _wethBal(address(market)),
            market.lpPool(0) + market.insuranceFund(0) + market.totalCollateral(0),
            "WETH accounting"
        );
        assertEq(
            wsteth.balanceOf(address(market)),
            market.lpPool(1) + market.insuranceFund(1) + market.totalCollateral(1),
            "wstETH accounting"
        );
    }

    function _expectedLiqPrice(bool isLong, uint256 entry, uint256 lev) internal pure returns (uint256) {
        // spec: long  = entry * (1 - 1/lev + mm), short = entry * (1 + 1/lev - mm)
        // mm = 0.05% (of size) + liquidation fee 0.5% of margin (= 0.5%/lev of size)
        uint256 invLev = 1e18 / lev;
        uint256 mm = 0.0005e18 + 0.005e18 / lev;
        return isLong ? (entry * (1e18 - invLev + mm)) / 1e18 : (entry * (1e18 + invLev - mm)) / 1e18;
    }

    // =====================================================================
    // Open / close at 1x, 100x, 1000x
    // =====================================================================

    function _openCloseSamePrice(bool isLong, uint256 lev) internal {
        uint256 collateral = 0.1 ether;
        uint256 size = collateral * lev;
        uint256 fee = (size * 5) / 10_000;
        uint256 before = _wethBal(alice);
        uint256 id = _open(alice, 0, collateral, isLong, lev);
        assertEq(before - _wethBal(alice), collateral + fee, "collateral + open fee pulled");

        WstETHPerpMarket.Position memory pos = market.getPosition(id);
        assertEq(pos.size, size);
        assertEq(pos.entryPrice, price);
        assertEq(pos.leverage, lev);

        _close(alice, id);
        assertEq(_wethBal(alice), before - 2 * fee, "only open+close fees lost");
        assertEq(market.getPosition(id).owner, address(0));
        _assertSolvent();
    }

    function test_OpenClose_1x_Long() public {
        _openCloseSamePrice(true, 1);
    }

    function test_OpenClose_1x_Short() public {
        _openCloseSamePrice(false, 1);
    }

    function test_OpenClose_100x_Long() public {
        _openCloseSamePrice(true, 100);
    }

    function test_OpenClose_100x_Short() public {
        _openCloseSamePrice(false, 100);
    }

    function test_OpenClose_1000x_Long() public {
        _openCloseSamePrice(true, 1000);
    }

    function test_OpenClose_1000x_Short() public {
        _openCloseSamePrice(false, 1000);
    }

    function test_LongProfit_100x() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 100); // size 10 ETH
        uint256 before = _wethBal(alice);
        _setPrice(_bps(price, 10_000)); // +1%
        _close(alice, id);
        // pnl = 10 * 1% = 0.1, close fee = 0.005
        assertApproxEqAbs(_wethBal(alice) - before, 0.1 ether + 0.1 ether - 0.005 ether, 1e6);
        _assertSolvent();
    }

    function test_ShortProfit_100x() public {
        uint256 id = _open(alice, 0, 0.1 ether, false, 100);
        uint256 before = _wethBal(alice);
        _setPrice(_bps(price, -10_000)); // -1%
        _close(alice, id);
        assertApproxEqAbs(_wethBal(alice) - before, 0.1 ether + 0.1 ether - 0.005 ether, 1e6);
        _assertSolvent();
    }

    function test_LongLoss_10x() public {
        uint256 id = _open(alice, 0, 1 ether, true, 10);
        uint256 before = _wethBal(alice);
        _setPrice(_bps(price, -5_000)); // -0.5%
        _close(alice, id);
        // pnl = -10 * 0.5% = -0.05, close fee 0.005
        assertApproxEqAbs(_wethBal(alice) - before, 1 ether - 0.05 ether - 0.005 ether, 1e6);
        _assertSolvent();
    }

    function test_NativeEth_OpenAndClose() public {
        uint256 lev = 100;
        uint256 value = 0.1 ether + (0.1 ether * lev * 5) / 10_000;
        uint256 ethBefore = alice.balance;
        vm.prank(alice);
        uint256 id = market.openPositionETH{value: value}(true, lev, type(uint256).max, block.timestamp, 0, 0);
        WstETHPerpMarket.Position memory pos = market.getPosition(id);
        assertEq(pos.collateralToken, 0);
        assertApproxEqAbs(pos.collateralAmount, 0.1 ether, 1);
        vm.prank(alice);
        market.closePosition(id, 0, block.timestamp, true);
        assertApproxEqAbs(ethBefore - alice.balance, 2 * 0.005 ether, 2);
        _assertSolvent();
    }

    function test_WstethCollateral_OpenClose() public {
        uint256 collateral = 0.05 ether; // wstETH
        uint256 before = wsteth.balanceOf(alice);
        uint256 id = _open(alice, 1, collateral, true, 10);
        WstETHPerpMarket.Position memory pos = market.getPosition(id);
        assertEq(pos.margin, (collateral * price) / 1e18);
        _close(alice, id);
        // fees: 2 * 0.05% * size, size = 10 * margin; in wstETH units = 2 * 0.005 * collateral
        assertApproxEqAbs(before - wsteth.balanceOf(alice), (collateral * 10) / 1000, 1e3);
        _assertSolvent();
    }

    // =====================================================================
    // Leverage limits
    // =====================================================================

    function test_RevertWhen_LeverageAbove1000() public {
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, 1001, 1000));
        _open(alice, 0, 0.01 ether, true, 1001);
    }

    function test_RevertWhen_LeverageZero() public {
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, 0, 1000));
        _open(alice, 0, 0.01 ether, true, 0);
    }

    function test_RevertWhen_NativeEthLeverageAbove1000() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, 5000, 1000));
        market.openPositionETH{value: 1 ether}(true, 5000, type(uint256).max, block.timestamp, 0, 0);
    }

    function test_DynamicLeverageTiers() public {
        _open(alice, 0, 0.1 ether, true, 1000); // tier 1 ok
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, 201, 200));
        _open(alice, 0, 0.5 ether, true, 201);
        _open(alice, 0, 0.5 ether, true, 200);
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, 51, 50));
        _open(alice, 0, 2 ether, false, 51);
        _open(alice, 0, 2 ether, false, 50);
        _assertSolvent();
    }

    // =====================================================================
    // Liquidation
    // =====================================================================

    function test_LiquidationPrice_MatchesSpecFormula() public {
        uint256[3] memory levs = [uint256(1), 100, 1000];
        for (uint256 i = 0; i < 3; ++i) {
            uint256 idL = _open(alice, 0, 0.1 ether, true, levs[i]);
            uint256 idS = _open(alice, 0, 0.1 ether, false, levs[i]);
            assertApproxEqRel(market.liquidationPrice(idL), _expectedLiqPrice(true, price, levs[i]), 1e9);
            assertApproxEqRel(market.liquidationPrice(idS), _expectedLiqPrice(false, price, levs[i]), 1e9);
        }
    }

    function test_Liquidate_Long_1000x() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 1000); // size 100 ETH
        uint256 liq = market.liquidationPrice(id);
        assertLt(liq, price);
        assertGt(liq, _bps(price, -600)); // within 0.06%

        _moveAndSettle(_bps(price, -400)); // -0.04%: above liquidation price
        assertFalse(market.isLiquidatable(id));
        vm.prank(keeper);
        vm.expectRevert(WstETHPerpMarket.NotLiquidatable.selector);
        market.liquidate(id);

        uint256 insBefore = market.insuranceFund(0);
        _moveAndSettle(_bps(market.getPosition(id).entryPrice, -600)); // -0.06%
        assertTrue(market.isLiquidatable(id));
        uint256 kBefore = _wethBal(keeper);
        vm.prank(keeper);
        market.liquidate(id);
        // equity = 0.1 - 100 * 0.06% = 0.04; reward = 0.5% of 0.1 = 0.0005; rest to insurance
        assertEq(_wethBal(keeper) - kBefore, 0.0005 ether);
        assertApproxEqAbs(market.insuranceFund(0) - insBefore, 0.0395 ether, 1e9);
        assertEq(market.getPosition(id).owner, address(0));
        assertEq(market.longOpenInterest(), 0);
        _assertSolvent();
    }

    function test_Liquidate_Short_1000x() public {
        uint256 id = _open(alice, 0, 0.1 ether, false, 1000);
        uint256 entry = market.getPosition(id).entryPrice;
        assertGt(market.liquidationPrice(id), entry);
        _moveAndSettle(_bps(entry, 600)); // +0.06%
        uint256 kBefore = _wethBal(keeper);
        vm.prank(keeper);
        market.liquidate(id);
        assertEq(_wethBal(keeper) - kBefore, 0.0005 ether);
        assertEq(market.shortOpenInterest(), 0);
        _assertSolvent();
    }

    function test_Liquidate_Long_100x_BadDebtCoveredByInsurance() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 100);
        uint256 entry = market.getPosition(id).entryPrice;
        _moveAndSettle(_bps(entry, -20_000)); // -2% -> equity = 0.1 - 0.2 = -0.1
        uint256 lpBefore = market.lpPool(0);
        uint256 insBefore = market.insuranceFund(0);
        vm.prank(keeper);
        market.liquidate(id);
        assertEq(_wethBal(keeper), 100 ether); // no reward: equity negative
        uint256 covered = insBefore < 0.1 ether ? insBefore : 0.1 ether;
        assertEq(market.insuranceFund(0), insBefore - covered);
        assertEq(market.lpPool(0), lpBefore + 0.1 ether + covered);
        _assertSolvent();
    }

    function test_Liquidation_UsesTwapNotSpot() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 1000);
        vm.warp(block.timestamp + 1);
        _setPrice(_bps(price, -1_000)); // spot -0.1%, TWAP still ~entry
        vm.prank(keeper);
        vm.expectRevert(WstETHPerpMarket.NotLiquidatable.selector);
        market.liquidate(id);
        _skip(301);
        vm.prank(keeper);
        market.liquidate(id);
        _assertSolvent();
    }

    function test_Liquidation_IsPermissionlessAndFull() public {
        uint256 id = _open(alice, 0, 0.5 ether, true, 200);
        _moveAndSettle(_bps(price, -4_600)); // -0.46% -> equity 0.04 < maintenance 0.0525
        address random = makeAddr("random");
        vm.prank(random);
        market.liquidate(id);
        assertEq(market.getPosition(id).size, 0); // fully closed
        assertGt(_wethBal(random), 0);
    }

    // =====================================================================
    // Oracle safety
    // =====================================================================

    function test_StaleOracle_BlocksEverything() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 100);
        vm.warp(block.timestamp + STALENESS + 1);

        vm.expectRevert();
        _open(bob, 0, 0.1 ether, true, 10);
        vm.prank(alice);
        vm.expectRevert();
        market.closePosition(id, 0, block.timestamp, false);
        vm.prank(keeper);
        vm.expectRevert();
        market.liquidate(id);
        vm.expectRevert();
        oracle.peekPrice();

        _setPrice(price); // fresh again
        _close(alice, id);
    }

    function test_SequencerDown_PausesOpensAndLiquidations() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 1000);
        _moveAndSettle(_bps(price, -1_000)); // liquidatable
        sequencerFeed.setRound(1, block.timestamp, block.timestamp); // down

        vm.expectRevert(PriceOracle.SequencerDown.selector);
        _open(bob, 0, 0.1 ether, true, 10);
        vm.prank(keeper);
        vm.expectRevert(PriceOracle.SequencerDown.selector);
        market.liquidate(id);

        // back up: still paused during the 3600s grace period
        sequencerFeed.setRound(0, block.timestamp, block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(PriceOracle.SequencerGracePeriodNotOver.selector, block.timestamp));
        _open(bob, 0, 0.1 ether, true, 10);
        vm.prank(keeper);
        vm.expectRevert();
        market.liquidate(id);
        _skip(3600);
        vm.expectRevert();
        market.liquidate(id); // exactly at grace end -> still blocked
        _skip(1);
        vm.prank(keeper);
        market.liquidate(id);
        _open(bob, 0, 0.1 ether, true, 10);
        _assertSolvent();
    }

    function test_SequencerDown_CloseStillAllowed() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 10);
        sequencerFeed.setRound(1, block.timestamp, block.timestamp);
        _close(alice, id);
    }

    function test_CircuitBreaker_PriceJumpOver2Percent() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 10);
        vm.warp(block.timestamp + 1);
        _setPrice(_bps(price, 25_000)); // +2.5% in one round
        vm.expectRevert(PriceOracle.CircuitBreakerActive.selector);
        _open(bob, 0, 0.1 ether, true, 10);
        vm.prank(alice);
        vm.expectRevert(PriceOracle.CircuitBreakerActive.selector);
        market.closePosition(id, 0, block.timestamp, false);

        // Latch it permissionlessly
        vm.prank(keeper);
        oracle.tripBreaker();
        assertTrue(oracle.breakerTripped());
        vm.warp(block.timestamp + BREAKER_COOLDOWN + 1);
        _setPrice(price);
        vm.expectRevert(PriceOracle.CircuitBreakerActive.selector);
        _open(bob, 0, 0.1 ether, true, 10);

        vm.prank(owner);
        oracle.resetBreaker();
        _open(bob, 0, 0.1 ether, true, 10);
    }

    function test_CircuitBreaker_SmallMoveOk() public {
        vm.warp(block.timestamp + 1);
        _setPrice(_bps(price, 19_000)); // +1.9%
        _open(bob, 0, 0.1 ether, true, 10);
        vm.expectRevert(PriceOracle.BreakerConditionNotMet.selector);
        oracle.tripBreaker();
    }

    function _deployUniPool(uint256 targetPrice) internal returns (MockUniswapV3Pool pool) {
        (address t0, address t1) = address(wsteth) < address(weth)
            ? (address(wsteth), address(weth))
            : (address(weth), address(wsteth));
        pool = new MockUniswapV3Pool(t0, t1, 0);
        vm.prank(owner);
        oracle.setUniswapPool(IUniswapV3PoolOracle(address(pool)));
        // find tick with quote closest to targetPrice (1.0001^tick ~ price)
        int24 tick = int24(int256((_ln(targetPrice) * 1e18) / _ln(1.0001e18) / 1e18));
        if (t0 != address(wsteth)) tick = -tick;
        pool.setTick(tick);
    }

    function _ln(uint256 x) internal pure returns (uint256) {
        // ln(x/1e18) * 1e18 for x in [1e18, 2e18] via atanh series
        int256 y = ((int256(x) - 1e18) * 1e18) / (int256(x) + 1e18);
        int256 y2 = (y * y) / 1e18;
        int256 term = y;
        int256 sum;
        for (uint256 k = 1; k < 40; k += 2) {
            sum += term / int256(k);
            term = (term * y2) / 1e18;
        }
        return uint256(2 * sum);
    }

    function test_Uniswap_SanityCheck() public {
        MockUniswapV3Pool pool = _deployUniPool(price);
        (bool ok, uint256 uni) = oracle.uniswapTwap();
        assertTrue(ok);
        assertApproxEqRel(uni, price, 0.0002e18);
        _setPrice(uni); // aligned
        _open(alice, 0, 0.1 ether, true, 10);

        // Chainlink deviates 0.6% from Uniswap -> blocked
        _setPrice((uni * 10_060) / 10_000);
        vm.expectRevert();
        _open(alice, 0, 0.1 ether, true, 10);

        // within 0.4% -> ok
        _setPrice((uni * 10_040) / 10_000);
        _open(alice, 0, 0.1 ether, true, 10);
        pool; // silence
    }

    function test_Uniswap_FallbackWhenChainlinkFails() public {
        _deployUniPool(price);
        (, uint256 uni) = oracle.uniswapTwap();
        _setPrice(uni);
        oracle.update(); // stores last good Chainlink price
        vm.mockCallRevert(address(wstethFeed), abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector), "down");
        assertEq(oracle.peekPrice(), uni);
        _open(alice, 0, 0.1 ether, true, 10);
        vm.clearMockedCalls();
    }

    function test_Oracle_UnavailableWithoutFallback() public {
        vm.mockCallRevert(address(wstethFeed), abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector), "down");
        vm.expectRevert(PriceOracle.OracleUnavailable.selector);
        oracle.peekPrice();
        vm.clearMockedCalls();
    }

    function test_EthUsdPrice() public view {
        uint256 p = oracle.ethUsdPrice();
        assertGt(p, 100e18);
        assertLt(p, 100_000e18);
    }

    // =====================================================================
    // Funding, SL/TP, slippage, risk caps
    // =====================================================================

    function test_Funding_LongsPayWhenImbalanced() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 100); // 10 ETH long, no shorts
        int256 rate = market.currentFundingRate();
        assertEq(rate, int256(0.0001e18) + int256(0.000032e18));
        _skip(8 hours);
        market.accrueFunding();
        WstETHPerpMarket.PositionView memory v = market.getPositionView(id);
        assertEq(v.funding, (int256(10 ether) * rate) / 1e18);
        uint256 before = _wethBal(alice);
        _close(alice, id);
        assertApproxEqAbs(_wethBal(alice) - before, uint256(int256(0.1 ether) - 0.005 ether - v.funding), 1e6);
        _assertSolvent();
    }

    function test_Funding_ShortsPayWhenImbalanced_NetOfDriftPremium() public {
        uint256 id = _open(alice, 0, 0.1 ether, false, 100);
        _skip(8 hours);
        WstETHPerpMarket.PositionView memory v = market.getPositionView(id);
        // rate = -factor (100% short imbalance) + drift premium paid by longs: shorts pay factor - drift
        int256 expected = (int256(10 ether) * (int256(0.0001e18) - int256(0.000032e18))) / 1e18;
        assertEq(v.funding, expected);
    }

    function test_StopLossAndTakeProfit() public {
        vm.prank(alice);
        uint256 id = market.openPosition(
            WstETHPerpMarket.OpenParams(0, 0.1 ether, true, 100, type(uint256).max, block.timestamp, _bps(price, -2_000), _bps(price, 3_000))
        );
        vm.expectRevert(WstETHPerpMarket.TriggerNotReached.selector);
        market.executeStopLossTakeProfit(id);
        uint256 before = _wethBal(alice);
        _setPrice(_bps(price, 3_000)); // +0.3% -> TP
        assertTrue(market.isTriggerExecutable(id));
        vm.prank(keeper);
        market.executeStopLossTakeProfit(id);
        // pnl = 10 * 0.3% = 0.03, fee 0.005
        assertApproxEqAbs(_wethBal(alice) - before, 0.1 ether + 0.03 ether - 0.005 ether, 1e9);

        uint256 id2 = _open(bob, 0, 0.1 ether, false, 50);
        vm.prank(bob);
        market.setStopLossTakeProfit(id2, _bps(price, 1_000), 0);
        _setPrice(_bps(price, 1_500));
        vm.prank(keeper);
        market.executeStopLossTakeProfit(id2);
        assertEq(market.getPosition(id2).owner, address(0));
        _assertSolvent();
    }

    function test_RevertWhen_InvalidStopLoss() public {
        vm.prank(alice);
        vm.expectRevert(WstETHPerpMarket.InvalidStopLossTakeProfit.selector);
        market.openPosition(WstETHPerpMarket.OpenParams(0, 0.1 ether, true, 10, type(uint256).max, block.timestamp, price + 1, 0));
    }

    function test_SlippageAndDeadline() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.SlippageExceeded.selector, price, price - 1));
        market.openPosition(WstETHPerpMarket.OpenParams(0, 0.1 ether, true, 10, price - 1, block.timestamp, 0, 0));
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.SlippageExceeded.selector, price, price + 1));
        market.openPosition(WstETHPerpMarket.OpenParams(0, 0.1 ether, false, 10, price + 1, block.timestamp, 0, 0));
        vm.expectRevert(WstETHPerpMarket.DeadlineExpired.selector);
        market.openPosition(WstETHPerpMarket.OpenParams(0, 0.1 ether, true, 10, type(uint256).max, block.timestamp - 1, 0, 0));
        vm.stopPrank();
    }

    function test_OnlyOwnerCanClose() public {
        uint256 id = _open(alice, 0, 0.1 ether, true, 10);
        vm.prank(bob);
        vm.expectRevert(WstETHPerpMarket.NotPositionOwner.selector);
        market.closePosition(id, 0, block.timestamp, false);
    }

    function test_MaxOpenInterestPerSide() public {
        vm.prank(owner);
        market.setRiskParams(50 ether, 5_000, 0.001 ether);
        vm.expectRevert(WstETHPerpMarket.OpenInterestCapExceeded.selector);
        _open(alice, 0, 0.1 ether, true, 1000);
        _open(alice, 0, 0.1 ether, true, 400);
    }

    function test_GlobalNetExposureCap() public {
        vm.prank(owner);
        market.setRiskParams(10_000 ether, 10, 0.001 ether); // 0.1% of ~1125 ETH pool ~ 1.1 ETH net
        vm.expectRevert(WstETHPerpMarket.NetExposureCapExceeded.selector);
        _open(alice, 0, 0.1 ether, true, 100);
        _open(alice, 0, 0.1 ether, true, 10);
        _open(bob, 0, 0.1 ether, false, 10); // hedged side always fine
    }

    function test_InsuranceGets20PercentOfFees() public {
        uint256 insBefore = market.insuranceFund(0);
        uint256 lpBefore = market.lpPool(0);
        _open(alice, 0, 0.1 ether, true, 100); // fee 0.005
        assertEq(market.insuranceFund(0) - insBefore, 0.001 ether);
        assertEq(market.lpPool(0) - lpBefore, 0.004 ether);
    }

    function test_Pause() public {
        vm.prank(owner);
        market.pause();
        vm.expectRevert();
        _open(alice, 0, 0.1 ether, true, 10);
        vm.prank(owner);
        market.unpause();
        _open(alice, 0, 0.1 ether, true, 10);
    }

    function test_LiquidityWithdraw() public {
        uint256 shares = market.balanceOf(lp);
        vm.prank(lp);
        uint256 out = market.withdrawLiquidity(shares / 10, 0, 0, false);
        assertGt(out, 0);
        _assertSolvent();
    }

    // =====================================================================
    // Reentrancy
    // =====================================================================

    function test_Reentrancy_CloseDuringEthPayout() public {
        vm.deal(address(this), 10 ether);
        vm.deal(address(this), 10 ether);
        ReentrancyAttacker attacker = new ReentrancyAttacker(market);
        uint256 id1 = attacker.open{value: 0.2 ether}(10);
        uint256 id2 = attacker.open{value: 0.2 ether}(10);
        vm.expectRevert(WstETHPerpMarket.EthTransferFailed.selector);
        attacker.attack(id1, id2, 0);
        assertEq(market.getPosition(id1).owner, address(attacker));
        assertEq(market.getPosition(id2).owner, address(attacker));
        _assertSolvent();
    }

    function test_Reentrancy_LiquidateDuringEthPayout() public {
        vm.deal(address(this), 10 ether);
        ReentrancyAttacker attacker = new ReentrancyAttacker(market);
        uint256 id1 = attacker.open{value: 0.2 ether}(10);
        uint256 victim = _open(alice, 0, 0.1 ether, true, 10);
        vm.expectRevert(WstETHPerpMarket.EthTransferFailed.selector);
        attacker.attack(id1, victim, 1);
    }

    function test_Reentrancy_OpenDuringEthPayout() public {
        vm.deal(address(this), 10 ether);
        ReentrancyAttacker attacker = new ReentrancyAttacker(market);
        uint256 id1 = attacker.open{value: 0.2 ether}(10);
        vm.expectRevert(WstETHPerpMarket.EthTransferFailed.selector);
        attacker.attack(id1, 0, 2);
    }

    // =====================================================================
    // Fuzzing
    // =====================================================================

    function _boundedLev(uint256 collateral, uint256 lev) internal view returns (uint256) {
        return bound(lev, 1, market.maxLeverageFor(collateral));
    }

    function testFuzz_OpenCloseSamePrice(uint256 collateral, uint256 lev, bool isLong) public {
        collateral = bound(collateral, 0.001 ether, 5 ether);
        lev = _boundedLev(collateral, lev);
        uint256 size = collateral * lev;
        uint256 fee = (size * 5) / 10_000;
        uint256 before = _wethBal(alice);
        uint256 id = _open(alice, 0, collateral, isLong, lev);
        assertEq(market.getPosition(id).size, size);
        _close(alice, id);
        assertEq(before - _wethBal(alice), 2 * fee);
        _assertSolvent();
    }

    function testFuzz_RevertWhen_LeverageAboveMax(uint256 lev) public {
        lev = bound(lev, 1001, type(uint128).max);
        vm.expectRevert(abi.encodeWithSelector(WstETHPerpMarket.InvalidLeverage.selector, lev, 1000));
        _open(alice, 0, 0.01 ether, true, lev);
    }

    function testFuzz_LiquidationBoundary(uint256 collateral, uint256 lev, bool isLong) public {
        collateral = bound(collateral, 0.001 ether, 1 ether);
        lev = bound(lev, 60, market.maxLeverageFor(collateral)); // keep each move below the 2% breaker
        uint256 id = _open(alice, 0, collateral, isLong, lev);
        uint256 liq = market.liquidationPrice(id);
        assertApproxEqRel(liq, _expectedLiqPrice(isLong, price, lev), 1e9);

        // 0.01% on the safe side: not liquidatable
        uint256 safe = isLong ? (liq * 10_001) / 10_000 : (liq * 9_999) / 10_000;
        _moveAndSettle(safe);
        assertFalse(market.isLiquidatable(id));
        // 0.01% beyond: liquidatable
        uint256 bad = isLong ? (liq * 9_999) / 10_000 : (liq * 10_001) / 10_000;
        _moveAndSettle(bad);
        assertTrue(market.isLiquidatable(id));
        vm.prank(keeper);
        market.liquidate(id);
        _assertSolvent();
    }

    function testFuzz_PnlSymmetry(uint256 collateral, uint256 lev, int256 moveBps) public {
        collateral = bound(collateral, 0.001 ether, 1 ether);
        lev = bound(_boundedLev(collateral, lev), 1, 50);
        moveBps = bound(moveBps, -150, 150); // +-1.5%
        uint256 idL = _open(alice, 0, collateral, true, lev);
        uint256 idS = _open(bob, 0, collateral, false, lev);
        _setPrice(uint256(int256(price) + (int256(price) * moveBps) / 10_000));
        WstETHPerpMarket.PositionView memory vl = market.getPositionView(idL);
        WstETHPerpMarket.PositionView memory vs = market.getPositionView(idS);
        assertApproxEqAbs(vl.pnl, -vs.pnl, 2);
        int256 expected = (int256(collateral * lev) * moveBps) / 10_000;
        assertApproxEqAbs(vl.pnl, expected, 1e10);
    }
}
