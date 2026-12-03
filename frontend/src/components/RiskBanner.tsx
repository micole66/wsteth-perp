export function BridgeRiskBanner() {
  return (
    <div className="rounded-xl border border-amber-500/40 bg-amber-500/10 p-3 text-sm text-amber-200">
      <strong>Rischio bridge wstETH:</strong> su Arbitrum il wstETH è un token bridgato da Ethereum (bridge canonico
      Arbitrum / Lido). Un exploit del bridge, un upgrade malevolo o una pausa dei contratti possono rendere il wstETH
      su Arbitrum non rimborsabile o farlo scambiare a sconto rispetto al rapporto Chainlink. Le posizioni con
      collaterale wstETH sono esposte anche a questo rischio.
    </div>
  );
}

export function TestnetBanner() {
  return (
    <div className="rounded-xl border border-sky-500/40 bg-sky-500/10 p-3 text-sm text-sky-200">
      Arbitrum Sepolia: WETH, wstETH e feed Chainlink sono <strong>mock</strong> (gli indirizzi Arbitrum One non esistono
      su testnet). Nessun valore reale.
    </div>
  );
}
