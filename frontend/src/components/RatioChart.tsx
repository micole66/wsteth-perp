"use client";

import { useEffect, useState } from "react";
import type { RatioPoint } from "@/lib/hooks";

export function RatioChart({ history, live }: { history: RatioPoint[]; live?: bigint }) {
  const [samples, setSamples] = useState<RatioPoint[]>([]);
  useEffect(() => {
    if (live === undefined) return;
    const p = Number(live) / 1e18;
    setSamples((s) => (s.length && s[s.length - 1].p === p ? s : [...s.slice(-200), { t: Date.now() / 1000, p }]));
  }, [live]);

  const merged = [...history, ...samples.filter((s) => !history.length || s.t > history[history.length - 1].t)];
  const W = 640;
  const H = 220;
  if (merged.length < 2) {
    return <div className="flex h-[220px] items-center justify-center text-sm text-slate-500">In attesa dei dati del rapporto...</div>;
  }
  const ps = merged.map((x) => x.p);
  let min = Math.min(...ps);
  let max = Math.max(...ps);
  if (max - min < 1e-6) {
    min -= 0.0005;
    max += 0.0005;
  }
  const t0 = merged[0].t;
  const t1 = merged[merged.length - 1].t;
  const x = (t: number) => ((t - t0) / Math.max(1, t1 - t0)) * (W - 60);
  const y = (p: number) => H - 20 - ((p - min) / (max - min)) * (H - 40);
  const path = merged.map((pt, i) => `${i ? "L" : "M"}${x(pt.t).toFixed(1)},${y(pt.p).toFixed(1)}`).join(" ");
  const last = merged[merged.length - 1];
  const fmtT = (t: number) => new Date(t * 1000).toLocaleString("it-IT", { hour: "2-digit", minute: "2-digit", day: "2-digit", month: "2-digit" });
  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="h-[220px] w-full" role="img" aria-label="Grafico rapporto wstETH/ETH">
      {[0, 0.5, 1].map((f) => {
        const p = min + (max - min) * f;
        return (
          <g key={f}>
            <line x1={0} x2={W - 60} y1={y(p)} y2={y(p)} stroke="#1f2a3d" />
            <text x={W - 56} y={y(p) + 4} fontSize="10" fill="#64748b">{p.toFixed(5)}</text>
          </g>
        );
      })}
      <path d={path} fill="none" stroke="#38bdf8" strokeWidth="2" />
      <circle cx={x(last.t)} cy={y(last.p)} r="3" fill="#38bdf8" />
      <text x={0} y={H - 4} fontSize="10" fill="#64748b">{fmtT(t0)}</text>
      <text x={W - 60} y={H - 4} fontSize="10" fill="#64748b" textAnchor="end">{fmtT(t1)}</text>
    </svg>
  );
}
