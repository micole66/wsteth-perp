"use client";

import { ConnectButton } from "@rainbow-me/rainbowkit";
import { OracleStatus } from "@/components/OracleStatus";
import { PositionsList } from "@/components/PositionsList";
import { RatioChart } from "@/components/RatioChart";
import { BridgeRiskBanner, TestnetBanner } from "@/components/RiskBanner";
import { TestnetFaucet } from "@/components/TestnetFaucet";
import { TestWalletButton } from "@/components/TestWalletButton";
import { TradePanel } from "@/components/TradePanel";
import { fmtPrice } from "@/lib/format";
import { useDeployment, useMarketData, useRatioHistory } from "@/lib/hooks";

export default function Home() {
  const { chainId, deployment, ready } = useDeployment();
  const d = useMarketData();
  const history = useRatioHistory();
  return (
    <main className="mx-auto max-w-7xl space-y-4 p-4">
      <header className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="text-xl font-bold">wstETH/ETH Perp</h1>
          <p className="text-xs text-slate-400">Marginazione isolata · leva 1x-1000x · Arbitrum</p>
        </div>
        <div className="flex items-center gap-2">
          <TestWalletButton />
          <ConnectButton chainStatus="full" showBalance={false} />
        </div>
      </header>

      <BridgeRiskBanner />
      {deployment?.isTestnet && <TestnetBanner />}

      {!ready ? (
        <div className="panel text-sm text-amber-200">
          Nessun contratto configurato per la chain {chainId}. Imposta gli indirizzi in <code>.env.local</code> (vedi README) o
          cambia rete su Arbitrum Sepolia.
        </div>
      ) : (
        <>
          <OracleStatus d={d} />
          <div className="grid gap-4 lg:grid-cols-5">
            <div className="space-y-4 lg:col-span-3">
              <div className="panel">
                <div className="mb-2 flex items-baseline justify-between">
                  <div className="font-semibold">Rapporto wstETH/ETH</div>
                  <div className="font-mono text-2xl">{fmtPrice(d.price)}</div>
                </div>
                <RatioChart history={history} live={d.price} />
                <div className="text-xs text-slate-500">1 wstETH = {fmtPrice(d.price)} ETH · fonte: Chainlink wstETH/ETH</div>
              </div>
              <TestnetFaucet />
            </div>
            <div className="lg:col-span-2">
              <TradePanel d={d} />
            </div>
          </div>
          <PositionsList />
        </>
      )}
    </main>
  );
}
