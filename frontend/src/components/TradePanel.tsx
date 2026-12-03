"use client";

import { useMemo, useState } from "react";
import { maxUint256, type Address } from "viem";
import { useAccount, useReadContract } from "wagmi";
import { TOKEN_WETH, TOKEN_WSTETH } from "@/config/contracts";
import { mockErc20Abi } from "@/lib/abi";
import { marketWriteAbi } from "@/lib/abi-extra";
import { fmtEth, fmtPct, fmtPrice, fmtSigned, fmtUsd, parseEthInput, parseSlippageBps, WAD } from "@/lib/format";
import { useDeadline, useDeployment, useTx, type useMarketData } from "@/lib/hooks";
import { BPS, MAX_LEVERAGE, OPEN_FEE_BPS, quote } from "@/lib/math";

type Collateral = "ETH" | "WETH" | "wstETH";
const PRESETS = [1, 10, 50, 100, 200, 500, 1000];


export function TradePanel({ d }: { d: ReturnType<typeof useMarketData> }) {
  const { address } = useAccount();
  const { deployment } = useDeployment();
  const { send, status } = useTx();
  const deadline = useDeadline();
  const [collateral, setCollateral] = useState<Collateral>("ETH");
  const [amount, setAmount] = useState("0.01");
  const [leverage, setLeverage] = useState(100);
  const [slippage, setSlippage] = useState("0.3");
  const [sl, setSl] = useState("");
  const [tp, setTp] = useState("");

  const price = d.price;
  const amountWei = parseEthInput(amount) ?? 0n;
  const marginEth = collateral === "wstETH" ? (price ? (amountWei * price) / WAD : 0n) : amountWei;
  const qLong = useMemo(() => (price ? quote(marginEth, leverage, true, price) : undefined), [marginEth, leverage, price]);
  const qShort = useMemo(() => (price ? quote(marginEth, leverage, false, price) : undefined), [marginEth, leverage, price]);
  const maxLev = qLong?.maxLeverage ?? MAX_LEVERAGE;
  const levTooHigh = leverage > maxLev;
  const tooSmall = d.minCollateral !== undefined && marginEth < d.minCollateral;

  const tokenAddr = collateral === "WETH" ? deployment?.weth : collateral === "wstETH" ? deployment?.wsteth : undefined;
  const { data: allowance, refetch: refetchAllowance } = useReadContract({
    address: tokenAddr,
    abi: mockErc20Abi,
    functionName: "allowance",
    args: [address as Address, deployment?.market as Address],
    query: { enabled: Boolean(tokenAddr && address && deployment?.market), refetchInterval: 4000 },
  });

  // Open fee in collateral tokens (+1% buffer for price moves between quote and execution)
  const feeTokens = (amountWei * BigInt(leverage) * OPEN_FEE_BPS) / BPS;
  const required = amountWei + (feeTokens * 101n) / 100n;
  const needsApproval = tokenAddr !== undefined && (allowance as bigint | undefined ?? 0n) < required;

  const slipParsed = parseSlippageBps(slippage);
  const slipBps = slipParsed ?? 0n;
  const slParsed = parseEthInput(sl);
  const tpParsed = parseEthInput(tp);
  const inputError =
    parseEthInput(amount) === null ? "Importo non valido" :
    slipParsed === null ? "Slippage non valido (0-50%)" :
    slParsed === null ? "Stop Loss non valido" :
    tpParsed === null ? "Take Profit non valido" : undefined;
  const triggers = () => [slParsed ?? 0n, tpParsed ?? 0n] as const;

  const disabled = !address || !price || inputError !== undefined || amountWei === 0n || levTooHigh || tooSmall || d.paused || d.sequencerOk === false;

  async function open(isLong: boolean) {
    if (!deployment?.market || !price) return;
    const acceptable = isLong ? (price * (BPS + slipBps)) / BPS : (price * (BPS - slipBps)) / BPS;
    const [stopLoss, takeProfit] = triggers();
    const label = `Apri ${isLong ? "Long" : "Short"} wstETH/ETH ${leverage}x`;
    if (collateral === "ETH") {
      await send(label, {
        address: deployment.market,
        abi: marketWriteAbi,
        functionName: "openPositionETH",
        args: [isLong, BigInt(leverage), acceptable, deadline(), stopLoss, takeProfit],
        value: amountWei + feeTokens,
      });
    } else {
      await send(label, {
        address: deployment.market,
        abi: marketWriteAbi,
        functionName: "openPosition",
        args: [
          {
            collateralToken: collateral === "WETH" ? TOKEN_WETH : TOKEN_WSTETH,
            collateralAmount: amountWei,
            isLong,
            leverage: BigInt(leverage),
            acceptablePrice: acceptable,
            deadline: deadline(),
            stopLoss,
            takeProfit,
          },
        ],
      });
    }
    d.refetch();
  }

  async function approve() {
    if (!tokenAddr || !deployment?.market) return;
    await send(`Approva ${collateral}`, { address: tokenAddr, abi: mockErc20Abi, functionName: "approve", args: [deployment.market, maxUint256] });
    refetchAllowance();
  }

  const q = qLong;
  return (
    <div className="panel space-y-4">
      <div className="flex items-center justify-between">
        <div className="text-lg font-semibold">Apri posizione</div>
        <select className="input w-auto" value="wstETH/ETH" disabled aria-label="Coppia">
          <option>wstETH/ETH</option>
        </select>
      </div>

      <div>
        <label className="mb-1 block text-xs text-slate-400">Collaterale</label>
        <div className="flex gap-2">
          <select className="input w-32" value={collateral} onChange={(e) => setCollateral(e.target.value as Collateral)} aria-label="Token collaterale">
            <option value="ETH">ETH</option>
            <option value="WETH">WETH</option>
            <option value="wstETH">wstETH</option>
          </select>
          <input className="input" value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" aria-label="Importo collaterale" />
        </div>
        <div className="mt-1 text-xs text-slate-500">
          Margine: {fmtEth(marginEth, 6)} {fmtUsd(marginEth, d.ethUsd)} · leva max per questo margine: <strong>{maxLev}x</strong>
          {collateral === "ETH" && " · l'ETH nativo viene wrappato in WETH dal contratto"}
        </div>
      </div>

      <div>
        <div className="mb-1 flex items-center justify-between text-xs">
          <span className="text-slate-400">Leva</span>
          <input
            className={`input w-24 text-right font-mono ${leverage > 100 ? "text-short" : ""}`}
            type="number"
            min={1}
            max={MAX_LEVERAGE}
            value={leverage}
            onChange={(e) => setLeverage(Math.max(1, Math.min(MAX_LEVERAGE, Math.floor(Number(e.target.value) || 1))))}
            aria-label="Leva"
          />
        </div>
        <input
          type="range"
          className={`lev w-full ${leverage > 100 ? "accent-red-500" : "accent-sky-500"}`}
          min={1}
          max={MAX_LEVERAGE}
          value={leverage}
          onChange={(e) => setLeverage(Number(e.target.value))}
          aria-label="Slider leva"
        />
        <div className="mt-1 flex flex-wrap gap-1">
          {PRESETS.map((p) => (
            <button key={p} className={`rounded px-2 py-0.5 text-xs ${p > 100 ? "text-short" : ""} ${leverage === p ? "bg-slate-600" : "bg-slate-800"}`} onClick={() => setLeverage(p)}>
              {p}x
            </button>
          ))}
        </div>
        {leverage > 100 && (
          <div className="mt-2 rounded-lg border border-short/60 bg-short/10 p-2 text-sm text-short" role="alert">
            <strong>Con 1000x, un movimento dello 0,1% contro di te ti liquida.</strong>
            {q && <div className="text-xs">Con {leverage}x vieni liquidato con un movimento di circa {fmtPct(q.liqDistanceBps, 4)} contro di te.</div>}
          </div>
        )}
        {levTooHigh && <div className="mt-1 text-xs text-short">Leva oltre il limite per questo margine ({maxLev}x): fino a 0,1 ETH 1000x, fino a 1 ETH 200x, oltre 50x.</div>}
        {tooSmall && <div className="mt-1 text-xs text-short">Collaterale sotto il minimo ({fmtEth(d.minCollateral, 6)}).</div>}
      </div>

      <div className="grid grid-cols-2 gap-3 rounded-lg border border-border p-3 text-sm" data-testid="quote-card">
        <div className="text-slate-400">Size</div>
        <div className="text-right font-mono">{fmtEth(q?.size, 4)}</div>
        <div className="text-slate-400">Prezzo ingresso</div>
        <div className="text-right font-mono">{fmtPrice(price)}</div>
        <div className="text-slate-400">Prezzo liquidazione long</div>
        <div className="text-right font-mono text-long">{fmtPrice(qLong?.liqPrice)}</div>
        <div className="text-slate-400">Prezzo liquidazione short</div>
        <div className="text-right font-mono text-short">{fmtPrice(qShort?.liqPrice)}</div>
        <div className="text-slate-400">Margine</div>
        <div className="text-right font-mono">{fmtEth(q?.margin, 6)}</div>
        <div className="text-slate-400">Fee apertura / chiusura (0,05%)</div>
        <div className="text-right font-mono">{fmtEth(q?.openFee, 6)} / {fmtEth(q?.closeFee, 6)}</div>
        <div className="text-slate-400">PnL long +0,1% / -0,1%</div>
        <div className="text-right font-mono">
          <span className="text-long">{fmtSigned(qLong?.pnlUp)}</span> / <span className="text-short">{fmtSigned(qLong?.pnlDown)}</span>
        </div>
        <div className="text-slate-400">PnL short +0,1% / -0,1%</div>
        <div className="text-right font-mono">
          <span className="text-short">{fmtSigned(qShort?.pnlUp)}</span> / <span className="text-long">{fmtSigned(qShort?.pnlDown)}</span>
        </div>
      </div>

      <details className="text-sm">
        <summary className="cursor-pointer text-slate-400">Slippage, Stop Loss, Take Profit</summary>
        <div className="mt-2 grid grid-cols-3 gap-2">
          <label className="text-xs text-slate-400">Slippage %<input className="input mt-1" value={slippage} onChange={(e) => setSlippage(e.target.value)} /></label>
          <label className="text-xs text-slate-400">Stop Loss (prezzo)<input className="input mt-1" placeholder="es. 1,2400" value={sl} onChange={(e) => setSl(e.target.value)} /></label>
          <label className="text-xs text-slate-400">Take Profit (prezzo)<input className="input mt-1" placeholder="es. 1,2600" value={tp} onChange={(e) => setTp(e.target.value)} /></label>
        </div>
        <div className="mt-1 text-xs text-slate-500">Long: SL sotto e TP sopra il prezzo d&apos;ingresso. Short: il contrario. I trigger usano il prezzo oracolo.</div>
      </details>

      {inputError && <div className="text-sm text-short">{inputError}</div>}

      {needsApproval ? (
        <button className="btn w-full bg-sky-600 hover:bg-sky-500" disabled={!address} onClick={approve}>
          Approva {collateral}
        </button>
      ) : (
        <div className="grid grid-cols-2 gap-3">
          <button className="btn bg-long text-black hover:brightness-110" disabled={disabled} onClick={() => open(true)}>
            Apri Long wstETH/ETH
          </button>
          <button className="btn bg-short text-white hover:brightness-110" disabled={disabled} onClick={() => open(false)}>
            Apri Short wstETH/ETH
          </button>
        </div>
      )}
      {!address && <div className="text-center text-xs text-slate-500">Connetti il wallet per fare trading</div>}
      {status.msg && <div className={`text-xs ${status.kind === "error" ? "text-short" : status.kind === "ok" ? "text-long" : "text-slate-400"}`}>{status.msg}</div>}
    </div>
  );
}
