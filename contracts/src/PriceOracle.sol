// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {AggregatorV3Interface} from "./interfaces/AggregatorV3Interface.sol";
import {IUniswapV3PoolOracle} from "./interfaces/IUniswapV3PoolOracle.sol";
import {TickMath} from "./libraries/TickMath.sol";
import {FullMath} from "./libraries/FullMath.sol";

/// @title PriceOracle
/// @notice wstETH/ETH price source for the perp market on Arbitrum.
///         - Primary: Chainlink wstETH/ETH (normalised to 1e18).
///         - Sanity check / fallback: Uniswap V3 wstETH/WETH 5-minute TWAP (max 0.5% deviation).
///         - Chainlink L2 sequencer uptime feed with a 3600s grace period.
///         - Staleness check, 2% round-to-round circuit breaker.
///         - On-chain 5-minute TWAP of the validated price, used for liquidations.
contract PriceOracle is Ownable2Step {
    uint256 public constant BPS = 10_000;
    uint256 public constant TWAP_WINDOW = 300;
    uint256 public constant MAX_UNI_DEVIATION_BPS = 50; // 0.5%
    uint256 public constant MAX_ROUND_JUMP_BPS = 200; // 2%
    uint256 public constant SEQUENCER_GRACE_PERIOD = 3600;
    uint256 public constant OBSERVATION_CARDINALITY = 64;

    AggregatorV3Interface public immutable wstethEthFeed;
    AggregatorV3Interface public immutable ethUsdFeed;
    AggregatorV3Interface public immutable sequencerUptimeFeed;
    address public immutable baseToken; // wstETH
    uint256 private immutable wstethEthScale;
    uint256 private immutable ethUsdScale;

    IUniswapV3PoolOracle public uniswapPool; // optional
    bool public uniswapBaseIsToken0;

    uint256 public wstethEthMaxStaleness;
    uint256 public ethUsdMaxStaleness;
    uint256 public breakerCooldown;
    bool public breakerTripped;

    uint256 public lastGoodPrice;
    uint256 public lastGoodPriceTimestamp;

    struct Observation {
        uint64 timestamp;
        uint192 price;
        uint256 cumulative; // sum(price * seconds)
    }

    Observation[64] public observations;
    uint256 public observationIndex;
    uint256 public observationCount;

    event PriceRecorded(uint256 price, uint256 timestamp, bool fromChainlink);
    event UniswapPoolSet(address pool, bool baseIsToken0);
    event StalenessSet(uint256 wstethEth, uint256 ethUsd);
    event BreakerCooldownSet(uint256 cooldown);
    event BreakerTripped(uint256 price, uint256 previousPrice);
    event BreakerReset();

    error StalePrice(uint256 updatedAt, uint256 maxStaleness);
    error InvalidPrice();
    error OracleUnavailable();
    error PriceDeviationTooHigh(uint256 primary, uint256 referencePrice);
    error CircuitBreakerActive();
    error SequencerDown();
    error SequencerGracePeriodNotOver(uint256 upSince);
    error BreakerConditionNotMet();
    error InvalidConfig();

    constructor(
        address owner_,
        AggregatorV3Interface wstethEthFeed_,
        AggregatorV3Interface ethUsdFeed_,
        AggregatorV3Interface sequencerUptimeFeed_,
        address baseToken_,
        uint256 wstethEthMaxStaleness_,
        uint256 ethUsdMaxStaleness_,
        uint256 breakerCooldown_
    ) Ownable(owner_) {
        if (
            address(wstethEthFeed_) == address(0) || address(ethUsdFeed_) == address(0)
                || address(sequencerUptimeFeed_) == address(0) || baseToken_ == address(0)
        ) revert InvalidConfig();
        wstethEthFeed = wstethEthFeed_;
        ethUsdFeed = ethUsdFeed_;
        sequencerUptimeFeed = sequencerUptimeFeed_;
        baseToken = baseToken_;
        wstethEthScale = 10 ** (18 - wstethEthFeed_.decimals());
        ethUsdScale = 10 ** (18 - ethUsdFeed_.decimals());
        _setStaleness(wstethEthMaxStaleness_, ethUsdMaxStaleness_);
        breakerCooldown = breakerCooldown_;
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setUniswapPool(IUniswapV3PoolOracle pool) external onlyOwner {
        bool baseIsToken0;
        if (address(pool) != address(0)) {
            address t0 = pool.token0();
            address t1 = pool.token1();
            if (t0 != baseToken && t1 != baseToken) revert InvalidConfig();
            baseIsToken0 = t0 == baseToken;
        }
        uniswapPool = pool;
        uniswapBaseIsToken0 = baseIsToken0;
        emit UniswapPoolSet(address(pool), baseIsToken0);
    }

    function setStaleness(uint256 wstethEth, uint256 ethUsd) external onlyOwner {
        _setStaleness(wstethEth, ethUsd);
    }

    function setBreakerCooldown(uint256 cooldown) external onlyOwner {
        breakerCooldown = cooldown;
        emit BreakerCooldownSet(cooldown);
    }

    function resetBreaker() external onlyOwner {
        breakerTripped = false;
        emit BreakerReset();
    }

    function _setStaleness(uint256 wstethEth, uint256 ethUsd) internal {
        if (wstethEth == 0 || ethUsd == 0) revert InvalidConfig();
        wstethEthMaxStaleness = wstethEth;
        ethUsdMaxStaleness = ethUsd;
        emit StalenessSet(wstethEth, ethUsd);
    }

    // ---------------------------------------------------------------------
    // Price
    // ---------------------------------------------------------------------

    /// @notice Validates the current price, records it into the TWAP buffer and returns it (1e18 = 1 ETH per wstETH).
    function update() external returns (uint256 price) {
        uint256 observedAt;
        bool fromChainlink;
        (price, observedAt, fromChainlink) = _validatedPrice();
        if (fromChainlink) {
            lastGoodPrice = price;
            lastGoodPriceTimestamp = observedAt;
        }
        _record(price, observedAt);
        emit PriceRecorded(price, observedAt, fromChainlink);
    }

    /// @notice Validated spot price without writing state (reverts under the same conditions as `update`).
    function peekPrice() external view returns (uint256 price) {
        (price,,) = _validatedPrice();
    }

    /// @notice 5-minute TWAP of recorded prices, extended to `block.timestamp` with the last recorded price.
    function twap() public view returns (uint256) {
        uint256 count = observationCount;
        if (count == 0) revert OracleUnavailable();
        Observation memory last = observations[observationIndex];
        uint256 nowTs = block.timestamp;
        uint256 cumNow = last.cumulative + uint256(last.price) * (nowTs - last.timestamp);
        uint256 target = nowTs > TWAP_WINDOW ? nowTs - TWAP_WINDOW : 0;

        uint256 idx = observationIndex;
        Observation memory o;
        for (uint256 i = 0; i < count; ++i) {
            o = observations[idx];
            if (o.timestamp <= target) {
                uint256 cumTarget = o.cumulative + uint256(o.price) * (target - o.timestamp);
                return (cumNow - cumTarget) / TWAP_WINDOW;
            }
            idx = idx == 0 ? OBSERVATION_CARDINALITY - 1 : idx - 1;
        }
        // History shorter than the window: average over what is available.
        if (nowTs == o.timestamp) return last.price;
        return (cumNow - o.cumulative) / (nowTs - o.timestamp);
    }

    /// @notice Uniswap V3 5-minute TWAP (ok=false if the pool is unset or `observe` fails).
    function uniswapTwap() external view returns (bool ok, uint256 price) {
        if (address(uniswapPool) == address(0)) return (false, 0);
        return _tryUniswapTwap();
    }

    /// @notice ETH/USD price normalised to 1e18. Only used for USD display / PnL, never for margin logic.
    function ethUsdPrice() external view returns (uint256) {
        (, int256 answer,, uint256 updatedAt,) = ethUsdFeed.latestRoundData();
        if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp) revert InvalidPrice();
        if (block.timestamp - updatedAt > ethUsdMaxStaleness) revert StalePrice(updatedAt, ethUsdMaxStaleness);
        return uint256(answer) * ethUsdScale;
    }

    // ---------------------------------------------------------------------
    // Sequencer
    // ---------------------------------------------------------------------

    function checkSequencer() external view {
        (, int256 answer, uint256 startedAt,,) = sequencerUptimeFeed.latestRoundData();
        if (answer != 0) revert SequencerDown();
        if (startedAt == 0 || block.timestamp - startedAt <= SEQUENCER_GRACE_PERIOD) {
            revert SequencerGracePeriodNotOver(startedAt);
        }
    }

    function isSequencerOk() public view returns (bool) {
        try sequencerUptimeFeed.latestRoundData() returns (uint80, int256 answer, uint256 startedAt, uint256, uint80) {
            return answer == 0 && startedAt != 0 && block.timestamp - startedAt > SEQUENCER_GRACE_PERIOD;
        } catch {
            return false;
        }
    }

    // ---------------------------------------------------------------------
    // Circuit breaker
    // ---------------------------------------------------------------------

    /// @notice Permissionless: latches the breaker if the latest Chainlink round jumped more than 2% vs the previous round.
    function tripBreaker() external {
        (bool ok, uint256 price, uint256 updatedAt, uint80 roundId) = _readChainlink();
        if (!ok) revert OracleUnavailable();
        (bool jumped, uint256 prev) = _roundJump(roundId, price);
        if (!jumped || block.timestamp - updatedAt >= breakerCooldown) revert BreakerConditionNotMet();
        breakerTripped = true;
        emit BreakerTripped(price, prev);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _validatedPrice() internal view returns (uint256 price, uint256 observedAt, bool fromChainlink) {
        if (breakerTripped) revert CircuitBreakerActive();
        (bool ok, uint256 clPrice, uint256 updatedAt, uint80 roundId) = _readChainlink();

        if (ok) {
            if (block.timestamp - updatedAt > wstethEthMaxStaleness) {
                revert StalePrice(updatedAt, wstethEthMaxStaleness);
            }
            (bool jumped,) = _roundJump(roundId, clPrice);
            if (jumped && block.timestamp - updatedAt < breakerCooldown) revert CircuitBreakerActive();
            if (address(uniswapPool) != address(0)) {
                (bool uniOk, uint256 uniPrice) = _tryUniswapTwap();
                if (uniOk && _deviationBps(clPrice, uniPrice) > MAX_UNI_DEVIATION_BPS) {
                    revert PriceDeviationTooHigh(clPrice, uniPrice);
                }
            }
            return (clPrice, updatedAt, true);
        }

        // Chainlink failed: fall back to Uniswap TWAP, bounded by the last good Chainlink price.
        if (address(uniswapPool) == address(0) || lastGoodPrice == 0) revert OracleUnavailable();
        (bool ok2, uint256 uni) = _tryUniswapTwap();
        if (!ok2) revert OracleUnavailable();
        if (_deviationBps(uni, lastGoodPrice) > MAX_UNI_DEVIATION_BPS) revert PriceDeviationTooHigh(uni, lastGoodPrice);
        return (uni, block.timestamp, false);
    }

    function _readChainlink() internal view returns (bool ok, uint256 price, uint256 updatedAt, uint80 roundId) {
        try wstethEthFeed.latestRoundData() returns (
            uint80 rId, int256 answer, uint256, uint256 upd, uint80
        ) {
            if (answer <= 0 || upd == 0 || upd > block.timestamp) return (false, 0, 0, 0);
            return (true, uint256(answer) * wstethEthScale, upd, rId);
        } catch {
            return (false, 0, 0, 0);
        }
    }

    function _roundJump(uint80 roundId, uint256 price) internal view returns (bool jumped, uint256 prev) {
        // Lower 64 bits are the aggregator round inside the current phase.
        if (uint64(roundId) <= 1) return (false, 0);
        try wstethEthFeed.getRoundData(roundId - 1) returns (uint80, int256 answer, uint256, uint256, uint80) {
            if (answer <= 0) return (false, 0);
            prev = uint256(answer) * wstethEthScale;
            jumped = _deviationBps(price, prev) > MAX_ROUND_JUMP_BPS;
        } catch {
            return (false, 0);
        }
    }

    function _tryUniswapTwap() internal view returns (bool, uint256) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = uint32(TWAP_WINDOW);
        secondsAgos[1] = 0;
        try uniswapPool.observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            int56 delta = tickCumulatives[1] - tickCumulatives[0];
            int56 window = int56(int256(TWAP_WINDOW));
            int24 tick = int24(delta / window);
            if (delta < 0 && (delta % window != 0)) tick--;
            return (true, _quoteAtTick(tick));
        } catch {
            return (false, 0);
        }
    }

    /// @dev Quote of 1e18 base token in quote token. Both wstETH and WETH have 18 decimals.
    function _quoteAtTick(int24 tick) internal view returns (uint256) {
        uint160 sqrtRatioX96 = TickMath.getSqrtRatioAtTick(tick);
        uint256 baseAmount = 1e18;
        if (sqrtRatioX96 <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtRatioX96) * sqrtRatioX96;
            return uniswapBaseIsToken0
                ? FullMath.mulDiv(ratioX192, baseAmount, 1 << 192)
                : FullMath.mulDiv(1 << 192, baseAmount, ratioX192);
        }
        uint256 ratioX128 = FullMath.mulDiv(sqrtRatioX96, sqrtRatioX96, 1 << 64);
        return uniswapBaseIsToken0
            ? FullMath.mulDiv(ratioX128, baseAmount, 1 << 128)
            : FullMath.mulDiv(1 << 128, baseAmount, ratioX128);
    }

    function _record(uint256 price, uint256 observedAt) internal {
        uint256 count = observationCount;
        if (count == 0) {
            observations[0] = Observation(uint64(block.timestamp), uint192(price), 0);
            observationCount = 1;
            return;
        }
        Observation memory last = observations[observationIndex];
        if (last.price == price) return;
        // The price became effective at `observedAt` (Chainlink updatedAt), clamped to [last.timestamp, now].
        uint256 ts = observedAt < last.timestamp ? last.timestamp : observedAt;
        if (ts > block.timestamp) ts = block.timestamp;
        if (ts == last.timestamp) {
            observations[observationIndex].price = uint192(price);
            return;
        }
        uint256 cumulative = last.cumulative + uint256(last.price) * (ts - last.timestamp);
        uint256 next = (observationIndex + 1) % OBSERVATION_CARDINALITY;
        observations[next] = Observation(uint64(ts), uint192(price), cumulative);
        observationIndex = next;
        if (count < OBSERVATION_CARDINALITY) observationCount = count + 1;
    }

    function _deviationBps(uint256 a, uint256 b) internal pure returns (uint256) {
        uint256 diff = a > b ? a - b : b - a;
        return (diff * BPS) / b;
    }
}
