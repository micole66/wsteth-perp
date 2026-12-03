import { createPublicClient, createWalletClient, formatEther, http, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { marketAbi, mockAggregatorAbi, oracleAbi } from "./abi.js";
import { loadConfig } from "./config.js";

const cfg = loadConfig();
const publicClient = createPublicClient({ chain: cfg.chain, transport: http(cfg.rpcUrl) });
const account = cfg.privateKey ? privateKeyToAccount(cfg.privateKey) : undefined;
const walletClient = account ? createWalletClient({ account, chain: cfg.chain, transport: http(cfg.rpcUrl) }) : undefined;

const log = (...args: unknown[]) => console.log(new Date().toISOString(), ...args);
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const errMsg = (e: unknown) => (e as { shortMessage?: string }).shortMessage ?? (e as Error).message ?? String(e);

let lastOracleUpdate = 0;

/** Sends a tx after simulating it, so reverting calls (already liquidated, oracle paused...) cost no gas. */
async function send(address: Address, abi: any, functionName: string, args: readonly unknown[] = []): Promise<Hex | undefined> {
  if (!walletClient || !account) return undefined;
  const { request } = await publicClient.simulateContract({ account, address, abi, functionName, args } as any);
  const gas = await publicClient.estimateContractGas({ account, address, abi, functionName, args } as any);
  // Oracle writes (new TWAP slot, funding accrual) can cost more at execution than at estimation time.
  const hash = await walletClient.writeContract({ ...(request as any), gas: (gas * 13n) / 10n });
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${functionName} reverted in ${hash}`);
  return hash;
}

/** Arbitrum Sepolia only: keeps the mock Chainlink feeds fresh (60s staleness), optionally with a random walk. */
async function refreshMockFeeds() {
  if (!cfg.mockFeeds || !cfg.wstethEthFeed) return;
  const now = (await publicClient.getBlock()).timestamp;
  for (const feed of [cfg.wstethEthFeed, cfg.ethUsdFeed].filter(Boolean) as Address[]) {
    const [, answer, , updatedAt] = (await publicClient.readContract({
      address: feed,
      abi: mockAggregatorAbi,
      functionName: "latestRoundData",
    })) as readonly [bigint, bigint, bigint, bigint, bigint];
    const random = cfg.mockPriceMode === "random" && feed === cfg.wstethEthFeed;
    if (now - updatedAt < BigInt(cfg.mockFeedRefreshSec)) continue;
    let next = answer;
    if (random) {
      // Stays far below the 2% single-update circuit breaker.
      const bps = BigInt(Math.round((Math.random() * 2 - 1) * cfg.mockRandomWalkBps));
      next = answer + (answer * bps) / 10_000n;
    }
    try {
      await send(feed, mockAggregatorAbi, "setAnswer", [next]);
      log(`mock feed ${feed} -> ${next}`);
    } catch (e) {
      log(`mock feed refresh failed (is the keeper the feed owner/updater?): ${errMsg(e)}`);
    }
  }
}

async function pushOracle() {
  if (Date.now() - lastOracleUpdate < cfg.oracleUpdateIntervalMs) return;
  try {
    const hash = await send(cfg.oracle, oracleAbi, "update");
    lastOracleUpdate = Date.now();
    if (hash) log(`oracle.update() ${hash}`);
  } catch (e) {
    log(`oracle.update() skipped: ${errMsg(e)}`);
  }
}

async function openPositionIds(): Promise<bigint[]> {
  const count = (await publicClient.readContract({ address: cfg.market, abi: marketAbi, functionName: "openPositionCount" })) as bigint;
  const ids: bigint[] = [];
  for (let offset = 0n; offset < count; offset += cfg.pageSize) {
    const page = (await publicClient.readContract({
      address: cfg.market,
      abi: marketAbi,
      functionName: "getOpenPositionIds",
      args: [offset, cfg.pageSize],
    })) as readonly bigint[];
    ids.push(...page);
  }
  return ids;
}

async function check(id: bigint) {
  const read = (functionName: "isLiquidatable" | "isTriggerExecutable") =>
    publicClient.readContract({ address: cfg.market, abi: marketAbi, functionName, args: [id] }).catch(() => false) as Promise<boolean>;
  const [liquidatable, trigger] = await Promise.all([read("isLiquidatable"), read("isTriggerExecutable")]);
  return { id, liquidatable, trigger };
}

async function tick() {
  await refreshMockFeeds();
  await pushOracle();

  const [paused, sequencerOk] = await Promise.all([
    publicClient.readContract({ address: cfg.market, abi: marketAbi, functionName: "paused" }) as Promise<boolean>,
    publicClient.readContract({ address: cfg.oracle, abi: oracleAbi, functionName: "isSequencerOk" }) as Promise<boolean>,
  ]);
  if (paused) return log("market paused - nothing to do");
  if (!sequencerOk) return log("sequencer down or in 3600s grace period - liquidations paused");

  const ids = await openPositionIds();
  const results: Awaited<ReturnType<typeof check>>[] = [];
  for (let i = 0; i < ids.length; i += 25) results.push(...(await Promise.all(ids.slice(i, i + 25).map(check))));

  const liq = results.filter((r) => r.liquidatable);
  const trig = results.filter((r) => !r.liquidatable && r.trigger);
  log(`scanned ${ids.length} positions: ${liq.length} liquidatable, ${trig.length} SL/TP triggered`);

  for (const { id } of liq) {
    try {
      const hash = await send(cfg.market, marketAbi, "liquidate", [id]);
      log(hash ? `liquidated #${id} ${hash}` : `#${id} liquidatable (read-only mode, set KEEPER_PRIVATE_KEY)`);
    } catch (e) {
      log(`liquidate #${id} failed: ${errMsg(e)}`);
    }
  }
  for (const { id } of trig) {
    try {
      const hash = await send(cfg.market, marketAbi, "executeStopLossTakeProfit", [id]);
      log(hash ? `executed SL/TP #${id} ${hash}` : `#${id} SL/TP hit (read-only mode)`);
    } catch (e) {
      log(`SL/TP #${id} failed: ${errMsg(e)}`);
    }
  }
}

async function main() {
  log(`keeper on ${cfg.network} (chain ${cfg.chain.id}) market=${cfg.market} oracle=${cfg.oracle}`);
  if (account) {
    const bal = await publicClient.getBalance({ address: account.address });
    log(`keeper wallet ${account.address} balance ${formatEther(bal)} ETH`);
  } else {
    log("no KEEPER_PRIVATE_KEY: running in read-only mode");
  }
  do {
    try {
      await tick();
    } catch (e) {
      log(`tick error: ${errMsg(e)}`);
    }
    if (!cfg.once) await sleep(cfg.pollIntervalMs);
  } while (!cfg.once);
}

main();
