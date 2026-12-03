// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {PriceOracle} from "./PriceOracle.sol";

/// @title WstETHPerpMarket
/// @notice Isolated-margin perpetual on the wstETH/ETH ratio (price = ETH per 1 wstETH), leverage 1x-1000x.
///         Collateral: WETH (or native ETH, wrapped on deposit) or wstETH.
///         Counterparty: an LP pool (this contract's ERC20 shares) holding WETH and wstETH.
///         All margin/PnL/fee maths is in ETH value (1e18); token amounts are converted at the oracle price.
contract WstETHPerpMarket is ERC20, Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.UintSet;

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint256 public constant BPS = 10_000;
    uint256 public constant PRECISION = 1e18;
    uint256 public constant MAX_LEVERAGE = 1000;
    uint256 public constant OPEN_FEE_BPS = 5; // 0.05% of size
    uint256 public constant CLOSE_FEE_BPS = 5; // 0.05% of size
    uint256 public constant MAINTENANCE_MARGIN_BPS = 5; // 0.05% of size
    uint256 public constant LIQUIDATION_FEE_BPS = 50; // 0.5% of margin, paid to the liquidator
    uint256 public constant INSURANCE_FEE_SHARE_BPS = 2_000; // 20% of trading fees
    uint256 public constant FUNDING_INTERVAL = 8 hours;
    uint256 public constant TIER1_MAX_MARGIN = 0.1 ether; // <= 0.1 ETH -> 1000x
    uint256 public constant TIER2_MAX_MARGIN = 1 ether; // <= 1 ETH   -> 200x
    uint256 public constant TIER1_LEVERAGE = 1000;
    uint256 public constant TIER2_LEVERAGE = 200;
    uint256 public constant TIER3_LEVERAGE = 50;
    int256 public constant MAX_FUNDING_RATE = 0.005e18; // 0.5% per 8h cap

    uint8 public constant TOKEN_WETH = 0;
    uint8 public constant TOKEN_WSTETH = 1;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    IWETH public immutable weth;
    IERC20 public immutable wsteth;
    PriceOracle public immutable oracle;

    struct Position {
        address owner;
        uint8 collateralToken;
        bool isLong;
        uint64 openedAt;
        uint256 collateralAmount; // token units
        uint256 margin; // ETH value at open
        uint256 size; // ETH notional = margin * leverage
        uint256 leverage;
        uint256 entryPrice;
        int256 entryFundingIndex;
        uint256 stopLoss; // 0 = disabled
        uint256 takeProfit; // 0 = disabled
    }

    struct OpenParams {
        uint8 collateralToken;
        uint256 collateralAmount;
        bool isLong;
        uint256 leverage;
        uint256 acceptablePrice; // long: max price, short: min price
        uint256 deadline;
        uint256 stopLoss;
        uint256 takeProfit;
    }

    mapping(uint256 => Position) internal _positions;
    uint256 public nextPositionId = 1;
    EnumerableSet.UintSet internal _openPositionIds;
    mapping(address => EnumerableSet.UintSet) internal _userPositionIds;

    uint256 public longOpenInterest;
    uint256 public shortOpenInterest;
    uint256 public longSizeOverEntry; // sum(size * 1e18 / entry)
    uint256 public shortSizeOverEntry;

    int256 public longFundingIndex; // cumulative funding paid per unit of long size (1e18)
    int256 public shortFundingIndex; // cumulative funding paid per unit of short size (1e18)
    uint256 public lastFundingTime;
    int256 public fundingRateFactor; // per 8h at 100% long/short imbalance (1e18)
    int256 public driftPremiumRate; // per 8h, paid by longs to compensate wstETH staking drift (1e18)

    uint256[2] public lpPool; // LP liquidity per token
    uint256[2] public insuranceFund; // per token
    uint256[2] public totalCollateral; // trader collateral per token

    uint256 public maxOpenInterestPerSide; // ETH notional
    uint256 public maxNetExposureBps; // |longOI - shortOI| <= poolValue * bps / BPS
    uint256 public minCollateralValue; // ETH
    address public guardian;

    // ---------------------------------------------------------------------
    // Events / errors
    // ---------------------------------------------------------------------

    event PositionOpened(
        uint256 indexed id,
        address indexed owner,
        bool isLong,
        uint8 collateralToken,
        uint256 collateralAmount,
        uint256 margin,
        uint256 size,
        uint256 leverage,
        uint256 entryPrice,
        uint256 fee
    );
    event PositionClosed(
        uint256 indexed id, address indexed owner, uint256 exitPrice, int256 pnl, int256 funding, uint256 fee, uint256 payout
    );
    event PositionLiquidated(
        uint256 indexed id,
        address indexed owner,
        address indexed liquidator,
        uint256 markPrice,
        int256 equity,
        uint256 liquidatorReward,
        uint256 toInsurance,
        uint256 badDebtCovered
    );
    event StopLossTakeProfitSet(uint256 indexed id, uint256 stopLoss, uint256 takeProfit);
    event StopLossTakeProfitExecuted(uint256 indexed id, address indexed keeper, uint256 price, bool stopLoss);
    event FundingAccrued(int256 ratePer8h, uint256 periods, int256 longIndex, int256 shortIndex);
    event LiquidityDeposited(address indexed lp, uint8 token, uint256 amount, uint256 shares);
    event LiquidityWithdrawn(address indexed lp, uint8 token, uint256 amount, uint256 shares);
    event InsuranceFunded(address indexed from, uint8 token, uint256 amount);
    event RiskParamsSet(uint256 maxOpenInterestPerSide, uint256 maxNetExposureBps, uint256 minCollateralValue);
    event FundingParamsSet(int256 fundingRateFactor, int256 driftPremiumRate);
    event GuardianSet(address guardian);

    error InvalidToken();
    error InvalidLeverage(uint256 leverage, uint256 maxLeverage);
    error InvalidAmount();
    error DeadlineExpired();
    error SlippageExceeded(uint256 price, uint256 acceptablePrice);
    error InvalidStopLossTakeProfit();
    error OpenInterestCapExceeded();
    error NetExposureCapExceeded();
    error NotPositionOwner();
    error PositionNotFound();
    error NotLiquidatable();
    error TriggerNotReached();
    error InsufficientLiquidity();
    error InsufficientFee();
    error EthTransferFailed();
    error OnlyGuardian();
    error OnlyWeth();
    error InvalidParams();

    modifier onlyGuardian() {
        if (msg.sender != guardian && msg.sender != owner()) revert OnlyGuardian();
        _;
    }

    constructor(
        address owner_,
        IWETH weth_,
        IERC20 wsteth_,
        PriceOracle oracle_,
        uint256 maxOpenInterestPerSide_,
        uint256 maxNetExposureBps_,
        int256 fundingRateFactor_,
        int256 driftPremiumRate_
    ) ERC20("wstETH/ETH Perp LP", "wpLP") Ownable(owner_) {
        if (address(weth_) == address(0) || address(wsteth_) == address(0) || address(oracle_) == address(0)) {
            revert InvalidParams();
        }
        weth = weth_;
        wsteth = wsteth_;
        oracle = oracle_;
        guardian = owner_;
        lastFundingTime = block.timestamp;
        _setRiskParams(maxOpenInterestPerSide_, maxNetExposureBps_, 0.001 ether);
        _setFundingParams(fundingRateFactor_, driftPremiumRate_);
    }

    receive() external payable {
        if (msg.sender != address(weth)) revert OnlyWeth();
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    function setRiskParams(uint256 maxOi, uint256 maxNetBps, uint256 minCollateral) external onlyOwner {
        _setRiskParams(maxOi, maxNetBps, minCollateral);
    }

    function setFundingParams(int256 factor, int256 drift) external onlyOwner {
        _accrueFunding();
        _setFundingParams(factor, drift);
    }

    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function pause() external onlyGuardian {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function _setRiskParams(uint256 maxOi, uint256 maxNetBps, uint256 minCollateral) internal {
        if (maxNetBps > BPS) revert InvalidParams();
        maxOpenInterestPerSide = maxOi;
        maxNetExposureBps = maxNetBps;
        minCollateralValue = minCollateral;
        emit RiskParamsSet(maxOi, maxNetBps, minCollateral);
    }

    function _setFundingParams(int256 factor, int256 drift) internal {
        if (factor < 0 || factor > MAX_FUNDING_RATE || drift < -MAX_FUNDING_RATE || drift > MAX_FUNDING_RATE) {
            revert InvalidParams();
        }
        fundingRateFactor = factor;
        driftPremiumRate = drift;
        emit FundingParamsSet(factor, drift);
    }

    // ---------------------------------------------------------------------
    // Trading
    // ---------------------------------------------------------------------

    /// @notice Opens a position with ERC20 collateral. The caller must approve `collateralAmount + openFee` tokens.
    ///         The open fee is paid on top of the collateral so the full collateral backs the position.
    function openPosition(OpenParams calldata p) external nonReentrant whenNotPaused returns (uint256 id) {
        if (p.collateralToken > TOKEN_WSTETH) revert InvalidToken();
        uint256 feeTokens;
        (id, feeTokens) = _open(msg.sender, p, type(uint256).max);
        _token(p.collateralToken).safeTransferFrom(msg.sender, address(this), p.collateralAmount + feeTokens);
    }

    /// @notice Opens a position with native ETH. `msg.value` = collateral + open fee; the contract wraps it to WETH.
    function openPositionETH(
        bool isLong,
        uint256 leverage,
        uint256 acceptablePrice,
        uint256 deadline,
        uint256 stopLoss,
        uint256 takeProfit
    ) external payable nonReentrant whenNotPaused returns (uint256 id) {
        if (leverage == 0 || leverage > MAX_LEVERAGE) revert InvalidLeverage(leverage, MAX_LEVERAGE);
        uint256 collateral = (msg.value * BPS) / (BPS + leverage * OPEN_FEE_BPS);
        OpenParams memory p =
            OpenParams(TOKEN_WETH, collateral, isLong, leverage, acceptablePrice, deadline, stopLoss, takeProfit);
        (id,) = _open(msg.sender, p, msg.value - collateral);
        weth.deposit{value: msg.value}();
    }

    function closePosition(uint256 id, uint256 acceptablePrice, uint256 deadline, bool receiveETH)
        external
        nonReentrant
    {
        Position memory pos = _getPosition(id);
        if (pos.owner != msg.sender) revert NotPositionOwner();
        if (block.timestamp > deadline) revert DeadlineExpired();
        uint256 price = oracle.update();
        if (pos.isLong ? price < acceptablePrice : price > acceptablePrice) {
            revert SlippageExceeded(price, acceptablePrice);
        }
        _accrueFunding();
        _settle(id, pos, price, msg.sender, receiveETH);
    }

    function setStopLossTakeProfit(uint256 id, uint256 stopLoss, uint256 takeProfit) external {
        Position storage pos = _positions[id];
        if (pos.owner == address(0)) revert PositionNotFound();
        if (pos.owner != msg.sender) revert NotPositionOwner();
        _validateTriggers(pos.isLong, pos.entryPrice, stopLoss, takeProfit);
        pos.stopLoss = stopLoss;
        pos.takeProfit = takeProfit;
        emit StopLossTakeProfitSet(id, stopLoss, takeProfit);
    }

    /// @notice Permissionless: closes a position whose stop loss or take profit is hit at the oracle spot price.
    function executeStopLossTakeProfit(uint256 id) external nonReentrant whenNotPaused {
        Position memory pos = _getPosition(id);
        oracle.checkSequencer();
        uint256 price = oracle.update();
        (bool hit, bool isStopLoss) = _triggerHit(pos, price);
        if (!hit) revert TriggerNotReached();
        _accrueFunding();
        emit StopLossTakeProfitExecuted(id, msg.sender, price, isStopLoss);
        _settle(id, pos, price, pos.owner, false);
    }

    /// @notice Permissionless full liquidation using the 5-minute TWAP. Liquidator receives 0.5% of margin,
    ///         the rest of the remaining equity goes to the insurance fund.
    function liquidate(uint256 id) external nonReentrant whenNotPaused {
        Position memory pos = _getPosition(id);
        oracle.checkSequencer();
        uint256 spot = oracle.update();
        uint256 mark = _liquidationMark(pos.isLong, spot, oracle.twap());
        _accrueFunding();

        (int256 pnl, int256 funding, int256 equity) = _positionValue(pos, mark);
        (pnl, funding);
        uint256 liqFee = (pos.margin * LIQUIDATION_FEE_BPS) / BPS;
        uint256 maintenance = (pos.size * MAINTENANCE_MARGIN_BPS) / BPS + liqFee;
        if (equity >= int256(maintenance)) revert NotLiquidatable();

        // Effects
        _removePosition(id, pos);
        uint8 t = pos.collateralToken;
        totalCollateral[t] -= pos.collateralAmount;
        lpPool[t] += pos.collateralAmount;

        uint256 remaining = equity > 0 ? uint256(equity) : 0;
        uint256 rewardEth = remaining < liqFee ? remaining : liqFee;
        uint256 insuranceEth = remaining - rewardEth;

        uint256 toInsurance = _toToken(insuranceEth, t, spot);
        if (toInsurance > lpPool[t]) toInsurance = lpPool[t];
        lpPool[t] -= toInsurance;
        insuranceFund[t] += toInsurance;

        uint256 covered;
        if (equity < 0) {
            uint256 badDebt = _toToken(uint256(-equity), t, spot);
            covered = badDebt < insuranceFund[t] ? badDebt : insuranceFund[t];
            insuranceFund[t] -= covered;
            lpPool[t] += covered;
        }

        uint256 rewardTokens = _toToken(rewardEth, t, spot);
        emit PositionLiquidated(id, pos.owner, msg.sender, mark, equity, rewardTokens, toInsurance, covered);

        // Interactions
        if (rewardTokens > 0) _payOut(msg.sender, t, rewardTokens, spot, false, true);
    }

    // ---------------------------------------------------------------------
    // Liquidity
    // ---------------------------------------------------------------------

    function depositLiquidity(uint8 token, uint256 amount, uint256 minShares)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 shares)
    {
        if (token > TOKEN_WSTETH) revert InvalidToken();
        shares = _depositLiquidity(token, amount, minShares);
        _token(token).safeTransferFrom(msg.sender, address(this), amount);
    }

    function depositLiquidityETH(uint256 minShares) external payable nonReentrant whenNotPaused returns (uint256 shares) {
        shares = _depositLiquidity(TOKEN_WETH, msg.value, minShares);
        weth.deposit{value: msg.value}();
    }

    function withdrawLiquidity(uint256 shares, uint8 token, uint256 minAmount, bool receiveETH)
        external
        nonReentrant
        returns (uint256 amount)
    {
        if (token > TOKEN_WSTETH) revert InvalidToken();
        if (shares == 0) revert InvalidAmount();
        uint256 price = oracle.update();
        _accrueFunding();
        uint256 value = (poolValue(price) * shares) / totalSupply();
        amount = _toToken(value, token, price);
        if (amount < minAmount || amount > lpPool[token]) revert InsufficientLiquidity();
        _burn(msg.sender, shares);
        lpPool[token] -= amount;
        _checkExposure(price, longOpenInterest, shortOpenInterest);
        emit LiquidityWithdrawn(msg.sender, token, amount, shares);
        _transferOut(msg.sender, token, amount, receiveETH);
    }

    function fundInsurance(uint8 token, uint256 amount) external nonReentrant {
        if (token > TOKEN_WSTETH) revert InvalidToken();
        insuranceFund[token] += amount;
        emit InsuranceFunded(msg.sender, token, amount);
        _token(token).safeTransferFrom(msg.sender, address(this), amount);
    }

    // ---------------------------------------------------------------------
    // Funding
    // ---------------------------------------------------------------------

    function accrueFunding() external {
        _accrueFunding();
    }

    /// @notice Funding rate per 8h (1e18 = 100%). Positive: longs pay, shorts receive.
    function currentFundingRate() public view returns (int256 rate) {
        uint256 total = longOpenInterest + shortOpenInterest;
        if (total > 0) {
            int256 imbalance = ((int256(longOpenInterest) - int256(shortOpenInterest)) * int256(PRECISION)) / int256(total);
            rate = (imbalance * fundingRateFactor) / int256(PRECISION);
        }
        rate += driftPremiumRate;
        if (rate > MAX_FUNDING_RATE) rate = MAX_FUNDING_RATE;
        if (rate < -MAX_FUNDING_RATE) rate = -MAX_FUNDING_RATE;
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    struct PositionView {
        uint256 id;
        Position position;
        int256 pnl;
        int256 funding;
        int256 equity;
        uint256 liquidationPrice;
        uint256 markPrice;
        bool liquidatable;
    }

    function getPosition(uint256 id) external view returns (Position memory) {
        return _positions[id];
    }

    /// @notice Position details at the current oracle price (spot for PnL, TWAP for liquidatable flag).
    function getPositionView(uint256 id) public view returns (PositionView memory v) {
        Position memory pos = _positions[id];
        if (pos.owner == address(0)) revert PositionNotFound();
        uint256 spot = oracle.peekPrice();
        v.id = id;
        v.position = pos;
        v.markPrice = spot;
        (v.pnl, v.funding, v.equity) = _positionValue(pos, spot);
        v.liquidationPrice = liquidationPrice(id);
        v.liquidatable = isLiquidatable(id);
    }

    function getUserPositions(address user) external view returns (PositionView[] memory views) {
        uint256 n = _userPositionIds[user].length();
        views = new PositionView[](n);
        for (uint256 i = 0; i < n; ++i) {
            views[i] = getPositionView(_userPositionIds[user].at(i));
        }
    }

    function getUserPositionIds(address user) external view returns (uint256[] memory) {
        return _userPositionIds[user].values();
    }

    function openPositionCount() external view returns (uint256) {
        return _openPositionIds.length();
    }

    function getOpenPositionIds(uint256 offset, uint256 limit) external view returns (uint256[] memory ids) {
        uint256 n = _openPositionIds.length();
        if (offset >= n) return new uint256[](0);
        uint256 end = offset + limit > n ? n : offset + limit;
        ids = new uint256[](end - offset);
        for (uint256 i = offset; i < end; ++i) {
            ids[i - offset] = _openPositionIds.at(i);
        }
    }

    function isLiquidatable(uint256 id) public view returns (bool) {
        Position memory pos = _positions[id];
        if (pos.owner == address(0)) return false;
        uint256 spot;
        try oracle.peekPrice() returns (uint256 p) {
            spot = p;
        } catch {
            return false;
        }
        (,, int256 equity) = _positionValue(pos, _liquidationMark(pos.isLong, spot, oracle.twap()));
        return equity < int256(_maintenance(pos));
    }

    /// @dev Liquidation requires both the 5-minute TWAP and spot to breach maintenance: the TWAP alone could still
    ///      contain pre-entry prices right after a jump, spot alone is easier to manipulate.
    function _liquidationMark(bool isLong, uint256 spot, uint256 twapPrice) internal pure returns (uint256) {
        if (isLong) return spot > twapPrice ? spot : twapPrice;
        return spot < twapPrice ? spot : twapPrice;
    }

    function isTriggerExecutable(uint256 id) external view returns (bool hit) {
        Position memory pos = _positions[id];
        if (pos.owner == address(0)) return false;
        (hit,) = _triggerHit(pos, oracle.peekPrice());
    }

    /// @notice Price at which equity == maintenance margin (accounts for accrued funding).
    function liquidationPrice(uint256 id) public view returns (uint256) {
        Position memory pos = _positions[id];
        if (pos.owner == address(0)) revert PositionNotFound();
        int256 funding = _pendingFunding(pos);
        return _liquidationPrice(pos.isLong, pos.entryPrice, pos.margin, pos.size, funding);
    }

    /// @notice Quote for the UI: size, fee, liquidation price and PnL for a +/-0.1% move.
    function quoteOpen(uint256 marginEth, uint256 leverage, bool isLong, uint256 price)
        external
        pure
        returns (uint256 size, uint256 fee, uint256 liqPrice, int256 pnlUp01, int256 pnlDown01)
    {
        size = marginEth * leverage;
        fee = (size * OPEN_FEE_BPS) / BPS;
        liqPrice = _liquidationPrice(isLong, price, marginEth, size, 0);
        int256 move = int256(size / 1000); // 0.1%
        pnlUp01 = isLong ? move : -move;
        pnlDown01 = isLong ? -move : move;
    }

    function maxLeverageFor(uint256 marginEth) public pure returns (uint256) {
        if (marginEth <= TIER1_MAX_MARGIN) return TIER1_LEVERAGE;
        if (marginEth <= TIER2_MAX_MARGIN) return TIER2_LEVERAGE;
        return TIER3_LEVERAGE;
    }

    /// @notice LP pool value in ETH: liquidity minus traders' aggregate unrealised PnL.
    function poolValue(uint256 price) public view returns (uint256) {
        int256 assets = int256(lpPool[TOKEN_WETH] + (lpPool[TOKEN_WSTETH] * price) / PRECISION);
        int256 longPnl = int256((price * longSizeOverEntry) / PRECISION) - int256(longOpenInterest);
        int256 shortPnl = int256(shortOpenInterest) - int256((price * shortSizeOverEntry) / PRECISION);
        int256 value = assets - longPnl - shortPnl;
        return value > 0 ? uint256(value) : 0;
    }

    // ---------------------------------------------------------------------
    // Internal: trading
    // ---------------------------------------------------------------------

    function _open(address account, OpenParams memory p, uint256 feePaid) internal returns (uint256 id, uint256 feeTokens) {
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if (p.collateralAmount == 0) revert InvalidAmount();
        if (p.leverage == 0 || p.leverage > MAX_LEVERAGE) revert InvalidLeverage(p.leverage, MAX_LEVERAGE);

        oracle.checkSequencer();
        uint256 price = oracle.update();
        _accrueFunding();

        if (p.isLong ? price > p.acceptablePrice : price < p.acceptablePrice) {
            revert SlippageExceeded(price, p.acceptablePrice);
        }

        uint256 margin = p.collateralToken == TOKEN_WETH ? p.collateralAmount : (p.collateralAmount * price) / PRECISION;
        if (margin < minCollateralValue) revert InvalidAmount();
        uint256 maxLev = maxLeverageFor(margin);
        if (p.leverage > maxLev) revert InvalidLeverage(p.leverage, maxLev);
        _validateTriggers(p.isLong, price, p.stopLoss, p.takeProfit);

        uint256 size = margin * p.leverage;
        feeTokens = _toToken((size * OPEN_FEE_BPS) / BPS, p.collateralToken, price);
        if (feePaid != type(uint256).max) {
            if (feePaid < feeTokens) revert InsufficientFee();
            feeTokens = feePaid;
        }

        uint256 newLong = longOpenInterest;
        uint256 newShort = shortOpenInterest;
        if (p.isLong) newLong += size;
        else newShort += size;
        if (newLong > maxOpenInterestPerSide || newShort > maxOpenInterestPerSide) revert OpenInterestCapExceeded();
        _checkExposure(price, newLong, newShort);

        id = nextPositionId++;
        _positions[id] = Position({
            owner: account,
            collateralToken: p.collateralToken,
            isLong: p.isLong,
            openedAt: uint64(block.timestamp),
            collateralAmount: p.collateralAmount,
            margin: margin,
            size: size,
            leverage: p.leverage,
            entryPrice: price,
            entryFundingIndex: p.isLong ? longFundingIndex : shortFundingIndex,
            stopLoss: p.stopLoss,
            takeProfit: p.takeProfit
        });
        _openPositionIds.add(id);
        _userPositionIds[account].add(id);

        uint256 soe = (size * PRECISION) / price;
        if (p.isLong) {
            longOpenInterest = newLong;
            longSizeOverEntry += soe;
        } else {
            shortOpenInterest = newShort;
            shortSizeOverEntry += soe;
        }
        totalCollateral[p.collateralToken] += p.collateralAmount;
        _distributeFee(p.collateralToken, feeTokens);

        emit PositionOpened(
            id, account, p.isLong, p.collateralToken, p.collateralAmount, margin, size, p.leverage, price, feeTokens
        );
    }

    function _settle(uint256 id, Position memory pos, uint256 price, address recipient, bool receiveETH) internal {
        (int256 pnl, int256 funding, int256 equity) = _positionValue(pos, price);
        uint256 closeFee = (pos.size * CLOSE_FEE_BPS) / BPS;
        uint256 equityPos = equity > 0 ? uint256(equity) : 0;
        uint256 feeEth = closeFee < equityPos ? closeFee : equityPos;
        uint256 payoutEth = equityPos - feeEth;

        uint8 t = pos.collateralToken;
        _removePosition(id, pos);
        totalCollateral[t] -= pos.collateralAmount;
        lpPool[t] += pos.collateralAmount;

        uint256 feeTokens = _toToken(feeEth, t, price);
        uint256 insuranceCut = (feeTokens * INSURANCE_FEE_SHARE_BPS) / BPS;
        if (insuranceCut > lpPool[t]) insuranceCut = lpPool[t];
        lpPool[t] -= insuranceCut;
        insuranceFund[t] += insuranceCut;

        uint256 payoutTokens = _toToken(payoutEth, t, price);
        emit PositionClosed(id, pos.owner, price, pnl, funding, feeTokens, payoutTokens);
        if (payoutTokens > 0) _payOut(recipient, t, payoutTokens, price, receiveETH, true);
    }

    function _removePosition(uint256 id, Position memory pos) internal {
        uint256 soe = (pos.size * PRECISION) / pos.entryPrice;
        if (pos.isLong) {
            longOpenInterest -= pos.size;
            longSizeOverEntry = longSizeOverEntry > soe ? longSizeOverEntry - soe : 0;
        } else {
            shortOpenInterest -= pos.size;
            shortSizeOverEntry = shortSizeOverEntry > soe ? shortSizeOverEntry - soe : 0;
        }
        _openPositionIds.remove(id);
        _userPositionIds[pos.owner].remove(id);
        delete _positions[id];
    }

    function _positionValue(Position memory pos, uint256 price)
        internal
        view
        returns (int256 pnl, int256 funding, int256 equity)
    {
        int256 diff = int256(price) - int256(pos.entryPrice);
        if (!pos.isLong) diff = -diff;
        pnl = (int256(pos.size) * diff) / int256(pos.entryPrice);
        funding = _pendingFunding(pos);
        equity = int256(pos.margin) + pnl - funding;
    }

    function _pendingFunding(Position memory pos) internal view returns (int256) {
        (int256 longIdx, int256 shortIdx) = _projectedFundingIndices();
        int256 idx = pos.isLong ? longIdx : shortIdx;
        return (int256(pos.size) * (idx - pos.entryFundingIndex)) / int256(PRECISION);
    }

    function _maintenance(Position memory pos) internal pure returns (uint256) {
        return (pos.size * MAINTENANCE_MARGIN_BPS) / BPS + (pos.margin * LIQUIDATION_FEE_BPS) / BPS;
    }

    /// @dev long:  P = E * (1 - (margin - liqFee - funding)/size + mm)
    ///      short: P = E * (1 + (margin - liqFee - funding)/size - mm)
    function _liquidationPrice(bool isLong, uint256 entry, uint256 margin, uint256 size, int256 funding)
        internal
        pure
        returns (uint256)
    {
        int256 buffer = int256(margin) - int256((margin * LIQUIDATION_FEE_BPS) / BPS) - funding
            - int256((size * MAINTENANCE_MARGIN_BPS) / BPS);
        int256 move = (int256(entry) * buffer) / int256(size);
        int256 p = isLong ? int256(entry) - move : int256(entry) + move;
        return p > 0 ? uint256(p) : 0;
    }

    function _validateTriggers(bool isLong, uint256 price, uint256 sl, uint256 tp) internal pure {
        if (isLong) {
            if ((sl != 0 && sl >= price) || (tp != 0 && tp <= price)) revert InvalidStopLossTakeProfit();
        } else {
            if ((sl != 0 && sl <= price) || (tp != 0 && tp >= price)) revert InvalidStopLossTakeProfit();
        }
    }

    function _triggerHit(Position memory pos, uint256 price) internal pure returns (bool hit, bool isStopLoss) {
        if (pos.isLong) {
            if (pos.stopLoss != 0 && price <= pos.stopLoss) return (true, true);
            if (pos.takeProfit != 0 && price >= pos.takeProfit) return (true, false);
        } else {
            if (pos.stopLoss != 0 && price >= pos.stopLoss) return (true, true);
            if (pos.takeProfit != 0 && price <= pos.takeProfit) return (true, false);
        }
        return (false, false);
    }

    function _checkExposure(uint256 price, uint256 newLong, uint256 newShort) internal view {
        uint256 net = newLong > newShort ? newLong - newShort : newShort - newLong;
        if (net > (poolValue(price) * maxNetExposureBps) / BPS) revert NetExposureCapExceeded();
    }

    function _getPosition(uint256 id) internal view returns (Position memory pos) {
        pos = _positions[id];
        if (pos.owner == address(0)) revert PositionNotFound();
    }

    // ---------------------------------------------------------------------
    // Internal: funding
    // ---------------------------------------------------------------------

    function _accrueFunding() internal {
        uint256 periods = (block.timestamp - lastFundingTime) / FUNDING_INTERVAL;
        if (periods == 0) return;
        int256 rate = currentFundingRate();
        int256 delta = rate * int256(periods);
        longFundingIndex += delta;
        shortFundingIndex -= delta;
        lastFundingTime += periods * FUNDING_INTERVAL;
        emit FundingAccrued(rate, periods, longFundingIndex, shortFundingIndex);
    }

    function _projectedFundingIndices() internal view returns (int256 longIdx, int256 shortIdx) {
        uint256 periods = (block.timestamp - lastFundingTime) / FUNDING_INTERVAL;
        int256 delta = currentFundingRate() * int256(periods);
        return (longFundingIndex + delta, shortFundingIndex - delta);
    }

    // ---------------------------------------------------------------------
    // Internal: tokens
    // ---------------------------------------------------------------------

    function _depositLiquidity(uint8 token, uint256 amount, uint256 minShares) internal returns (uint256 shares) {
        if (amount == 0) revert InvalidAmount();
        uint256 price = oracle.update();
        _accrueFunding();
        uint256 value = token == TOKEN_WETH ? amount : (amount * price) / PRECISION;
        uint256 supply = totalSupply();
        uint256 pv = poolValue(price);
        shares = supply == 0 || pv == 0 ? value : (value * supply) / pv;
        if (shares == 0 || shares < minShares) revert InsufficientLiquidity();
        lpPool[token] += amount;
        _mint(msg.sender, shares);
        emit LiquidityDeposited(msg.sender, token, amount, shares);
    }

    function _distributeFee(uint8 t, uint256 feeTokens) internal {
        uint256 insuranceCut = (feeTokens * INSURANCE_FEE_SHARE_BPS) / BPS;
        insuranceFund[t] += insuranceCut;
        lpPool[t] += feeTokens - insuranceCut;
    }

    /// @dev Pays `amount` of token `t` from the LP pool; on shortfall uses the other token at oracle price,
    ///      then the insurance fund.
    function _payOut(address to, uint8 t, uint256 amount, uint256 price, bool receiveETH, bool allowInsurance)
        internal
    {
        uint8 o = 1 - t;
        uint256[2] memory out;

        uint256 fromT = amount < lpPool[t] ? amount : lpPool[t];
        lpPool[t] -= fromT;
        out[t] = fromT;
        uint256 shortT = amount - fromT;

        if (shortT > 0) {
            uint256 needO = _convert(shortT, t, o, price);
            uint256 fromO = needO < lpPool[o] ? needO : lpPool[o];
            lpPool[o] -= fromO;
            out[o] += fromO;
            shortT = needO == 0 ? 0 : (shortT * (needO - fromO)) / needO;
        }
        if (shortT > 0 && allowInsurance) {
            uint256 fromI = shortT < insuranceFund[t] ? shortT : insuranceFund[t];
            insuranceFund[t] -= fromI;
            out[t] += fromI;
            shortT -= fromI;
            if (shortT > 0) {
                uint256 needO = _convert(shortT, t, o, price);
                uint256 fromIO = needO < insuranceFund[o] ? needO : insuranceFund[o];
                insuranceFund[o] -= fromIO;
                out[o] += fromIO;
                shortT = needO == 0 ? 0 : (shortT * (needO - fromIO)) / needO;
            }
        }
        if (shortT > 0) revert InsufficientLiquidity();

        if (out[TOKEN_WETH] > 0) _transferOut(to, TOKEN_WETH, out[TOKEN_WETH], receiveETH);
        if (out[TOKEN_WSTETH] > 0) _transferOut(to, TOKEN_WSTETH, out[TOKEN_WSTETH], false);
    }

    function _transferOut(address to, uint8 t, uint256 amount, bool receiveETH) internal {
        if (t == TOKEN_WETH && receiveETH) {
            weth.withdraw(amount);
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert EthTransferFailed();
        } else {
            _token(t).safeTransfer(to, amount);
        }
    }

    function _toToken(uint256 ethValue, uint8 t, uint256 price) internal pure returns (uint256) {
        return t == TOKEN_WETH ? ethValue : (ethValue * PRECISION) / price;
    }

    function _convert(uint256 amount, uint8 from, uint8 to, uint256 price) internal pure returns (uint256) {
        if (from == to) return amount;
        return from == TOKEN_WETH ? (amount * PRECISION) / price : (amount * price) / PRECISION;
    }

    function _token(uint8 t) internal view returns (IERC20) {
        return t == TOKEN_WETH ? IERC20(address(weth)) : wsteth;
    }
}
