"use client";

import { fmtPrice, fmtUsd, WAD } from "@/lib/format";
import type { useMarketData } from "@/lib/hooks";

type Data = ReturnType<typeof useMarketData>;

function Dot({ ok }: { ok: boolean | undefined }) {
  const c = ok === undefined ? "bg-slate-500" : ok ? "bg-long" : "bg-short";
  return <span className={`inline-block h-2 w-2 rounded-full ${c}`} />;
}

export function OracleStatus({ d }: { d: Data }) {
  const fundingPct = d.fundingRate !== undefined ? Number(d.fundingRate) / 1e16 : undefined;
  const oiPct = (oi?: bigint) => (oi !== undefined && d.maxOi ? Number((oi * 10_000n) / d.maxOi) / 100 : 0);
  return (
    <div className="panel grid grid-cols-2 gap-3 text-xs md:grid-cols-4">
      <div>
        <div className="text-slate-400">Oracolo spot / TWAP 5m</div>
        <div className="font-mono text-sm">
          {fmtPrice(d.price)} / {fmtPrice(d.twap)}
        </div>
        <div className="text-slate-500">1 wstETH = {fmtUsd(d.price ?? 0n, d.ethUsd)} · ETH {fmtUsd(WAD, d.ethUsd)}</div>
      </div>
      <div className="space-y-1">
        <div className="flex items-center gap-2"><Dot ok={d.sequencerOk} /> Sequencer {d.sequencerOk === false ? "down / grace 3600s" : "ok"}</div>
        <div className="flex items-center gap-2"><Dot ok={!d.priceError} /> Oracolo {d.priceError ? "bloccato" : "ok"}</div>
        <div className="flex items-center gap-2"><Dot ok={d.breakerTripped === undefined ? undefined : !d.breakerTripped} /> Circuit breaker {d.breakerTripped ? "attivo" : "off"}</div>
        <div className="flex items-center gap-2"><Dot ok={d.paused === undefined ? undefined : !d.paused} /> Mercato {d.paused ? "in pausa" : "attivo"}</div>
      </div>
      <div>
        <div className="text-slate-400">Open interest (cap per lato)</div>
        <div className="text-long">Long {oiPct(d.longOi).toFixed(2)}%</div>
        <div className="text-short">Short {oiPct(d.shortOi).toFixed(2)}%</div>
      </div>
      <div>
        <div className="text-slate-400">Funding / 8h</div>
        <div className="font-mono text-sm">{fundingPct === undefined ? "-" : `${fundingPct.toFixed(4)}%`}</div>
        <div className="text-slate-500">{fundingPct !== undefined && fundingPct >= 0 ? "i long pagano gli short" : "gli short pagano i long"}</div>
      </div>
      {d.priceError && <div className="col-span-full text-short">Prezzo non disponibile: {d.priceError}</div>}
    </div>
  );
}
