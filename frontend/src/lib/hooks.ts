"use client";

import { useCallback, useState } from "react";
import { useAccount, useBlock, useChainId, usePublicClient, useReadContract, useReadContracts, useWriteContract } from "wagmi";
import type { Abi, Address } from "viem";
import { DEPLOYMENTS } from "@/config/contracts";
import { marketAbi, mockAggregatorAbi, oracleAbi } from "./abi";
import { errorMessage } from "./format";

const POLL = 4_000;

export function useDeployment() {
  const chainId = useChainId();
  const d = DEPLOYMENTS[chainId];
  return { chainId, deployment: d, ready: Boolean(d?.market && d?.oracle) };
}

export function useMarketData() {
  const { deployment, ready } = useDeployment();
  const market = { address: deployment?.market as Address, abi: marketAbi } as const;
  const oracle = { address: deployment?.oracle as Address, abi: oracleAbi } as const;
  const { data, refetch } = useReadContracts({
    allowFailure: true,
    contracts: [
      { ...oracle, functionName: "peekPrice" },
      { ...oracle, functionName: "twap" },
      { ...oracle, functionName: "ethUsdPrice" },
      { ...oracle, functionName: "isSequencerOk" },
      { ...oracle, functionName: "breakerTripped" },
      { ...market, functionName: "paused" },
      { ...market, functionName: "longOpenInterest" },
      { ...market, functionName: "shortOpenInterest" },
      { ...market, functionName: "maxOpenInterestPerSide" },
      { ...market, functionName: "currentFundingRate" },
      { ...market, functionName: "insuranceFund", args: [0n] },
      { ...market, functionName: "insuranceFund", args: [1n] },
      { ...market, functionName: "minCollateralValue" },
      { ...oracle, functionName: "lastGoodPrice" },
    ],
    query: { enabled: ready, refetchInterval: POLL },
  });
  const r = <T,>(i: number) => (data?.[i]?.status === "success" ? (data[i].result as T) : undefined);
  return {
    ready,
    price: r<bigint>(0),
    priceError: data?.[0]?.status === "failure" ? errorMessage(data[0].error) : undefined,
    twap: r<bigint>(1),
    ethUsd: r<bigint>(2),
    sequencerOk: r<boolean>(3),
    breakerTripped: r<boolean>(4),
    paused: r<boolean>(5),
    longOi: r<bigint>(6),
    shortOi: r<bigint>(7),
    maxOi: r<bigint>(8),
    fundingRate: r<bigint>(9),
    insuranceWeth: r<bigint>(10),
    insuranceWsteth: r<bigint>(11),
    minCollateral: r<bigint>(12),
    lastGoodPrice: r<bigint>(13),
    refetch,
  };
}

export type RatioPoint = { t: number; p: number };

/** Last `n` rounds of the wstETH/ETH Chainlink (or mock) feed for the ratio chart. */
export function useRatioHistory(n = 60) {
  const { deployment, ready } = useDeployment();
  const { data: feed } = useReadContract({
    address: deployment?.oracle,
    abi: oracleAbi,
    functionName: "wstethEthFeed",
    query: { enabled: ready },
  });
  const { data: latest } = useReadContract({
    address: feed as Address,
    abi: mockAggregatorAbi,
    functionName: "latestRoundData",
    query: { enabled: Boolean(feed), refetchInterval: 15_000 },
  });
  const latestId = latest?.[0];
  const ids: bigint[] = [];
  if (latestId !== undefined) for (let i = 0n; i < BigInt(n) && latestId - i > 0n; i++) ids.push(latestId - i);
  const { data } = useReadContracts({
    allowFailure: true,
    contracts: ids.map((id) => ({ address: feed as Address, abi: mockAggregatorAbi, functionName: "getRoundData", args: [id] }) as const),
    query: { enabled: ids.length > 0 },
  });
  const points: RatioPoint[] = (data ?? [])
    .filter((x) => x.status === "success")
    .map((x) => {
      const [, answer, , updatedAt] = x.result as readonly [bigint, bigint, bigint, bigint, bigint];
      return { t: Number(updatedAt), p: Number(answer) / 1e18 };
    })
    .filter((x) => x.t > 0 && x.p > 0)
    .sort((a, b) => a.t - b.t);
  return points;
}

export function useUserPositions() {
  const { address } = useAccount();
  const { deployment, ready } = useDeployment();
  return useReadContract({
    address: deployment?.market,
    abi: marketAbi,
    functionName: "getUserPositions",
    args: [address as Address],
    query: { enabled: ready && Boolean(address), refetchInterval: POLL },
  });
}

/** Deadline based on chain time, so it works on forks / time-warped devnets as well. */
export function useDeadline(seconds = 600) {
  const { data: block } = useBlock({ watch: true });
  return () => (block ? block.timestamp : BigInt(Math.floor(Date.now() / 1000))) + BigInt(seconds);
}

/** Simulates, sends and waits for a transaction, tracking a human-readable status. */
export function useTx() {
  const publicClient = usePublicClient();
  const { address } = useAccount();
  const { writeContractAsync } = useWriteContract();
  const [status, setStatus] = useState<{ kind: "idle" | "pending" | "ok" | "error"; msg?: string }>({ kind: "idle" });

  const send = useCallback(
    async (label: string, req: { address: Address; abi: Abi | readonly unknown[]; functionName: string; args?: readonly unknown[]; value?: bigint }) => {
      if (!publicClient || !address) return false;
      try {
        setStatus({ kind: "pending", msg: `${label}: conferma nel wallet...` });
        const { request } = await publicClient.simulateContract({ ...(req as any), account: address });
        const gas = await publicClient.estimateContractGas({ ...(req as any), account: address });
        // Oracle/funding writes can cost more at execution than at estimation time (e.g. a fresh TWAP slot).
        const hash = await writeContractAsync({ ...(request as any), gas: (gas * 13n) / 10n });
        setStatus({ kind: "pending", msg: `${label}: in attesa di conferma (${hash.slice(0, 10)}...)` });
        const receipt = await publicClient.waitForTransactionReceipt({ hash });
        if (receipt.status !== "success") throw new Error("transazione revertita");
        setStatus({ kind: "ok", msg: `${label}: confermata` });
        return true;
      } catch (e) {
        setStatus({ kind: "error", msg: `${label}: ${errorMessage(e)}` });
        return false;
      }
    },
    [publicClient, address, writeContractAsync],
  );
  return { send, status };
}
