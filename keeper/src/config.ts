import "dotenv/config";
import { readFileSync, existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { arbitrum, arbitrumSepolia } from "viem/chains";
import type { Address, Chain, Hex } from "viem";

const here = dirname(fileURLToPath(import.meta.url));

export type Deployment = {
  chainId: number;
  market: Address;
  oracle: Address;
  wstethEthFeed?: Address;
  ethUsdFeed?: Address;
  sequencerUptimeFeed?: Address;
};

const NETWORKS: Record<string, { chain: Chain; defaultRpc: string; file: string }> = {
  "arbitrum-sepolia": {
    chain: arbitrumSepolia,
    defaultRpc: "https://sepolia-rollup.arbitrum.io/rpc",
    file: "arbitrum-sepolia.json",
  },
  arbitrum: { chain: arbitrum, defaultRpc: "https://arb1.arbitrum.io/rpc", file: "arbitrum-one.json" },
};

function env(name: string): string | undefined {
  const v = process.env[name];
  return v && v.trim() !== "" ? v.trim() : undefined;
}

export function loadConfig() {
  const network = env("NETWORK") ?? "arbitrum-sepolia";
  const net = NETWORKS[network];
  if (!net) throw new Error(`Unknown NETWORK ${network} (use arbitrum-sepolia or arbitrum)`);

  const file = env("DEPLOYMENT_FILE")
    ? resolve(process.cwd(), env("DEPLOYMENT_FILE")!)
    : resolve(here, "../../contracts/deployments", net.file);
  const deployment: Partial<Deployment> = existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : {};
  const market = (env("MARKET_ADDRESS") ?? deployment.market) as Address | undefined;
  const oracle = (env("ORACLE_ADDRESS") ?? deployment.oracle) as Address | undefined;
  if (!market || !oracle) throw new Error(`Missing market/oracle address: set MARKET_ADDRESS/ORACLE_ADDRESS or deploy (${file})`);

  const rawPk = env("KEEPER_PRIVATE_KEY");
  const pk = rawPk ? ((rawPk.startsWith("0x") ? rawPk : `0x${rawPk}`) as Hex) : undefined;
  const isTestnet = net.chain.id === arbitrumSepolia.id;

  return {
    network,
    chain: net.chain,
    rpcUrl: env("RPC_URL") ?? net.defaultRpc,
    privateKey: pk,
    market,
    oracle,
    wstethEthFeed: deployment.wstethEthFeed,
    ethUsdFeed: deployment.ethUsdFeed,
    pollIntervalMs: Number(env("POLL_INTERVAL_MS") ?? 4000),
    pageSize: BigInt(env("PAGE_SIZE") ?? 200),
    oracleUpdateIntervalMs: Number(env("ORACLE_UPDATE_INTERVAL_MS") ?? 30000),
    mockFeeds: isTestnet && (env("MOCK_FEEDS") ?? "true") === "true",
    mockPriceMode: (env("MOCK_PRICE_MODE") ?? "hold") as "hold" | "random",
    mockRandomWalkBps: Number(env("MOCK_RANDOM_WALK_BPS") ?? 3),
    // Must stay below the 60s mock staleness limit; each refresh is one tx per feed.
    mockFeedRefreshSec: Number(env("MOCK_FEED_REFRESH_SEC") ?? 30),
    once: process.argv.includes("--once"),
  };
}

export type KeeperConfig = ReturnType<typeof loadConfig>;
