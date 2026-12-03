import { formatUnits } from "viem";

export const WAD = 10n ** 18n;

export function fmt(value: bigint | undefined, decimals = 18, digits = 4): string {
  if (value === undefined) return "-";
  const n = Number(formatUnits(value, decimals));
  return n.toLocaleString("it-IT", { minimumFractionDigits: digits, maximumFractionDigits: digits });
}

export const fmtEth = (v: bigint | undefined, digits = 4) => (v === undefined ? "-" : `${fmt(v, 18, digits)} ETH`);
export const fmtPrice = (v: bigint | undefined) => fmt(v, 18, 6);

export function fmtSigned(v: bigint | undefined, digits = 6, unit = "ETH"): string {
  if (v === undefined) return "-";
  const s = fmt(v < 0n ? -v : v, 18, digits);
  return `${v < 0n ? "-" : "+"}${s} ${unit}`;
}

/** `ethUsd` is the oracle ETH/USD price scaled to 1e18. */
export function fmtUsd(ethAmount: bigint | undefined, ethUsd: bigint | undefined): string {
  if (ethAmount === undefined || ethUsd === undefined) return "";
  const usd = Number(formatUnits(ethAmount * ethUsd, 36));
  return usd.toLocaleString("it-IT", { style: "currency", currency: "USD", maximumFractionDigits: 2 });
}

export function fmtPct(bps: number, digits = 3): string {
  return `${(bps / 100).toLocaleString("it-IT", { maximumFractionDigits: digits })}%`;
}

export function errorMessage(e: unknown): string {
  const err = e as { shortMessage?: string; message?: string; cause?: { data?: { errorName?: string } } };
  const name = err?.cause?.data?.errorName;
  const msg = err?.shortMessage ?? err?.message ?? String(e);
  return name && !msg.includes(name) ? `${msg} (${name})` : msg;
}
