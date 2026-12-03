// Mirrors the formulas in WstETHPerpMarket.sol so the UI quote matches on-chain execution.
export const BPS = 10_000n;
export const PRECISION = 10n ** 18n;
export const OPEN_FEE_BPS = 5n;
export const CLOSE_FEE_BPS = 5n;
export const MAINTENANCE_MARGIN_BPS = 5n;
export const LIQUIDATION_FEE_BPS = 50n;
export const MAX_LEVERAGE = 1000;

export function maxLeverageFor(marginEth: bigint): number {
  if (marginEth <= 10n ** 17n) return 1000; // <= 0.1 ETH
  if (marginEth <= PRECISION) return 200; // <= 1 ETH
  return 50;
}

/** Liquidation price: equity == size*mm + margin*liqFee. */
export function liquidationPrice(isLong: boolean, entry: bigint, margin: bigint, size: bigint, funding = 0n): bigint {
  if (size === 0n) return 0n;
  const buffer = margin - (margin * LIQUIDATION_FEE_BPS) / BPS - funding - (size * MAINTENANCE_MARGIN_BPS) / BPS;
  const move = (entry * buffer) / size;
  const p = isLong ? entry - move : entry + move;
  return p > 0n ? p : 0n;
}

export type Quote = {
  margin: bigint;
  size: bigint;
  openFee: bigint;
  closeFee: bigint;
  liqPrice: bigint;
  liqDistanceBps: number;
  pnlUp: bigint;
  pnlDown: bigint;
  maxLeverage: number;
};

export function quote(marginEth: bigint, leverage: number, isLong: boolean, price: bigint): Quote {
  const lev = BigInt(Math.max(1, Math.min(MAX_LEVERAGE, Math.floor(leverage))));
  const size = marginEth * lev;
  const liq = liquidationPrice(isLong, price, marginEth, size);
  const move = size / 1000n; // 0.1%
  const dist = price > 0n ? Number(((isLong ? price - liq : liq - price) * 1_000_000n) / price) / 100 : 0;
  return {
    margin: marginEth,
    size,
    openFee: (size * OPEN_FEE_BPS) / BPS,
    closeFee: (size * CLOSE_FEE_BPS) / BPS,
    liqPrice: liq,
    liqDistanceBps: dist,
    pnlUp: isLong ? move : -move,
    pnlDown: isLong ? -move : move,
    maxLeverage: maxLeverageFor(marginEth),
  };
}
