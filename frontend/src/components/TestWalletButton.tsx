"use client";

import { useAccount, useConnect } from "wagmi";

/** Local-only shortcut for the wagmi `mock` connector (enabled with NEXT_PUBLIC_ENABLE_TEST_WALLET). */
export function TestWalletButton() {
  const { isConnected } = useAccount();
  const { connectors, connect } = useConnect();
  const mock = connectors.find((c) => c.type === "mock");
  if (!mock || isConnected) return null;
  return (
    <button className="btn bg-slate-700 hover:bg-slate-600" onClick={() => connect({ connector: mock })}>
      Test wallet (anvil)
    </button>
  );
}
