"use client";

import { useState } from "react";
import { marketWriteAbi } from "@/lib/abi-extra";
import { fmt, fmtEth, fmtPrice, fmtSigned, parseEthInput } from "@/lib/format";
import { useDeadline, useDeployment, useTx, useUserPositions } from "@/lib/hooks";
import { BPS } from "@/lib/math";

type PositionView = NonNullable<ReturnType<typeof useUserPositions>["data"]>[number];


function Row({ v, onDone }: { v: PositionView; onDone: () => void }) {
  const { deployment } = useDeployment();
  const { send, status } = useTx();
  const deadline = useDeadline();
  const p = v.position;
  const [edit, setEdit] = useState(false);
  const [sl, setSl] = useState(p.stopLoss ? fmt(p.stopLoss, 18, 6).replace(/\./g, "") : "");
  const [tp, setTp] = useState(p.takeProfit ? fmt(p.takeProfit, 18, 6).replace(/\./g, "") : "");
  const [receiveETH, setReceiveETH] = useState(true);
  const market = deployment?.market;

  async function close() {
    if (!market) return;
    const slip = 30n; // 0.3%
    const acceptable = p.isLong ? (v.markPrice * (BPS - slip)) / BPS : (v.markPrice * (BPS + slip)) / BPS;
    if (await send(`Chiudi #${v.id}`, { address: market, abi: marketWriteAbi, functionName: "closePosition", args: [v.id, acceptable, deadline(), receiveETH] })) onDone();
  }
  async function saveTriggers() {
    if (!market || slParsed === null || tpParsed === null) return;
    if (await send(`SL/TP #${v.id}`, { address: market, abi: marketWriteAbi, functionName: "setStopLossTakeProfit", args: [v.id, slParsed, tpParsed] })) {
      setEdit(false);
      onDone();
    }
  }
  const slParsed = parseEthInput(sl);
  const tpParsed = parseEthInput(tp);
  const token = p.collateralToken === 0 ? "WETH" : "wstETH";
  return (
    <>
      <tr className="border-t border-border">
        <td className="py-2">#{v.id.toString()}</td>
        <td className={p.isLong ? "text-long" : "text-short"}>{p.isLong ? "Long" : "Short"} {p.leverage.toString()}x</td>
        <td className="font-mono">{fmtEth(p.size, 4)}</td>
        <td className="font-mono">{fmt(p.collateralAmount, 18, 6)} {token}</td>
        <td className="font-mono">{fmtPrice(p.entryPrice)}</td>
        <td className="font-mono">{fmtPrice(v.markPrice)}</td>
        <td className="font-mono text-amber-300">{fmtPrice(v.liquidationPrice)}</td>
        <td className={`font-mono ${v.pnl >= 0n ? "text-long" : "text-short"}`}>{fmtSigned(v.pnl)}</td>
        <td className="font-mono">{fmtSigned(-v.funding)}</td>
        <td className="font-mono text-xs">
          {p.stopLoss ? fmtPrice(p.stopLoss) : "-"} / {p.takeProfit ? fmtPrice(p.takeProfit) : "-"}
        </td>
        <td className="space-x-1 whitespace-nowrap text-right">
          {v.liquidatable && <span className="rounded bg-short/20 px-1 text-xs text-short">liquidabile</span>}
          <button className="btn bg-slate-700 px-2 py-1 hover:bg-slate-600" onClick={() => setEdit(!edit)}>SL/TP</button>
          <button className="btn bg-sky-600 px-2 py-1 hover:bg-sky-500" onClick={close}>Chiudi</button>
        </td>
      </tr>
      {(edit || status.msg) && (
        <tr>
          <td colSpan={11} className="pb-2">
            {edit && (
              <div className="flex flex-wrap items-end gap-2">
                <label className="text-xs text-slate-400">Stop Loss<input className="input mt-1 w-32" value={sl} onChange={(e) => setSl(e.target.value)} placeholder="0 = off" /></label>
                <label className="text-xs text-slate-400">Take Profit<input className="input mt-1 w-32" value={tp} onChange={(e) => setTp(e.target.value)} placeholder="0 = off" /></label>
                <button className="btn bg-slate-700 hover:bg-slate-600" disabled={slParsed === null || tpParsed === null} onClick={saveTriggers}>Salva SL/TP</button>
                {(slParsed === null || tpParsed === null) && <span className="text-xs text-short">Prezzo non valido</span>}
              </div>
            )}
            {p.collateralToken === 0 && (
              <label className="mt-1 flex items-center gap-1 text-xs text-slate-400">
                <input type="checkbox" checked={receiveETH} onChange={(e) => setReceiveETH(e.target.checked)} /> ricevi ETH nativo alla chiusura
              </label>
            )}
            {status.msg && <div className={`mt-1 text-xs ${status.kind === "error" ? "text-short" : "text-slate-400"}`}>{status.msg}</div>}
          </td>
        </tr>
      )}
    </>
  );
}

export function PositionsList() {
  const { data, refetch, isLoading } = useUserPositions();
  return (
    <div className="panel overflow-x-auto">
      <div className="mb-2 text-lg font-semibold">Le tue posizioni</div>
      {isLoading ? (
        <div className="text-sm text-slate-500">Caricamento...</div>
      ) : !data?.length ? (
        <div className="text-sm text-slate-500">Nessuna posizione aperta</div>
      ) : (
        <table className="w-full text-left text-sm">
          <thead className="text-xs text-slate-400">
            <tr>
              <th>ID</th><th>Direzione</th><th>Size</th><th>Collaterale</th><th>Ingresso</th><th>Mark</th><th>Liquidazione</th><th>PnL</th><th>Funding</th><th>SL / TP</th><th />
            </tr>
          </thead>
          <tbody>
            {data.map((v) => (
              <Row key={v.id.toString()} v={v} onDone={() => refetch()} />
            ))}
          </tbody>
        </table>
      )}
    </div>
  );
}
