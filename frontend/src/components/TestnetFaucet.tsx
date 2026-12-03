"use client";

import { parseEther, type Address } from "viem";
import { useAccount, useBalance, useReadContract } from "wagmi";
import { mockErc20Abi } from "@/lib/abi";
import { fmt } from "@/lib/format";
import { useDeployment, useTx } from "@/lib/hooks";

const wethAbi = [
  { type: "function", name: "deposit", stateMutability: "payable", inputs: [], outputs: [] },
] as const;

export function TestnetFaucet() {
  const { address } = useAccount();
  const { deployment } = useDeployment();
  const { send, status } = useTx();
  const { data: ethBal } = useBalance({ address, query: { refetchInterval: 4000 } });
  const balQuery = (token?: Address) =>
    ({ address: token, abi: mockErc20Abi, functionName: "balanceOf", args: [address as Address], query: { enabled: Boolean(token && address), refetchInterval: 4000 } }) as const;
  const wethBal = useReadContract(balQuery(deployment?.weth)).data as bigint | undefined;
  const wstBal = useReadContract(balQuery(deployment?.wsteth)).data as bigint | undefined;
  if (!address) return null;
  return (
    <div className="panel space-y-2 text-sm">
      <div className="font-semibold">Saldi</div>
      <div className="grid grid-cols-3 gap-2 font-mono text-xs">
        <div>ETH {fmt(ethBal?.value)}</div>
        <div>WETH {fmt(wethBal)}</div>
        <div>wstETH {fmt(wstBal)}</div>
      </div>
      {deployment?.isTestnet && deployment.wsteth && deployment.weth && (
        <div className="flex flex-wrap gap-2">
          <button className="btn bg-slate-700 hover:bg-slate-600" onClick={() => send("Faucet wstETH mock", { address: deployment.wsteth!, abi: mockErc20Abi, functionName: "faucet" })}>
            Ricevi 10 wstETH mock
          </button>
          <button className="btn bg-slate-700 hover:bg-slate-600" onClick={() => send("Wrap 0,01 ETH", { address: deployment.weth!, abi: wethAbi, functionName: "deposit", value: parseEther("0.01") })}>
            Wrap 0,01 ETH → WETH
          </button>
        </div>
      )}
      {status.msg && <div className={`text-xs ${status.kind === "error" ? "text-short" : "text-slate-400"}`}>{status.msg}</div>}
    </div>
  );
}
