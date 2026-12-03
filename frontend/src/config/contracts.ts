import type { Address } from "viem";
import { arbitrum, arbitrumSepolia } from "wagmi/chains";

export type MarketDeployment = {
  market?: Address;
  oracle?: Address;
  weth?: Address;
  wsteth?: Address;
  /** Mock tokens/feeds with public faucet (testnet only). */
  isTestnet: boolean;
};

const addr = (v: string | undefined) => (v && /^0x[0-9a-fA-F]{40}$/.test(v) ? (v as Address) : undefined);

export const DEPLOYMENTS: Record<number, MarketDeployment> = {
  [arbitrum.id]: {
    market: addr(process.env.NEXT_PUBLIC_ARBITRUM_MARKET),
    oracle: addr(process.env.NEXT_PUBLIC_ARBITRUM_ORACLE),
    // Arbitrum One token addresses (bridged wstETH and canonical WETH)
    weth: "0x82aF49447D8a07e3bd95BD0d56f35241523fBab1",
    wsteth: "0x5979D7b546E38E414F7E9822514be443A4800529",
    isTestnet: false,
  },
  [arbitrumSepolia.id]: {
    market: addr(process.env.NEXT_PUBLIC_SEPOLIA_MARKET),
    oracle: addr(process.env.NEXT_PUBLIC_SEPOLIA_ORACLE),
    weth: addr(process.env.NEXT_PUBLIC_SEPOLIA_WETH),
    wsteth: addr(process.env.NEXT_PUBLIC_SEPOLIA_WSTETH),
    isTestnet: true,
  },
};

export const DEFAULT_CHAIN_ID = arbitrumSepolia.id;

export const TOKEN_WETH = 0;
export const TOKEN_WSTETH = 1;
