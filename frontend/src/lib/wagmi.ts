import { connectorsForWallets } from "@rainbow-me/rainbowkit";
import {
  coinbaseWallet,
  injectedWallet,
  metaMaskWallet,
  rabbyWallet,
  rainbowWallet,
  walletConnectWallet,
} from "@rainbow-me/rainbowkit/wallets";
import { createConfig, http } from "wagmi";
import { arbitrum, arbitrumSepolia } from "wagmi/chains";
import { mock } from "wagmi/connectors";
import type { Address } from "viem";

const projectId = process.env.NEXT_PUBLIC_WALLETCONNECT_PROJECT_ID ?? "";

// Without a WalletConnect projectId only browser-injected wallets are offered.
const walletConnectors = connectorsForWallets(
  [
    {
      groupName: "Wallets",
      wallets: projectId
        ? [metaMaskWallet, rabbyWallet, rainbowWallet, coinbaseWallet, walletConnectWallet]
        : [injectedWallet, coinbaseWallet],
    },
  ],
  { appName: "wstETH/ETH Perp", projectId: projectId || "wsteth-perp-no-walletconnect" },
);

const testWallet =
  process.env.NEXT_PUBLIC_ENABLE_TEST_WALLET === "true" && process.env.NEXT_PUBLIC_TEST_WALLET_ADDRESS
    ? [mock({ accounts: [process.env.NEXT_PUBLIC_TEST_WALLET_ADDRESS as Address], features: { reconnect: true } })]
    : [];

const arbitrumRpc = process.env.NEXT_PUBLIC_ARBITRUM_RPC_URL || "https://arb1.arbitrum.io/rpc";
const sepoliaRpc = process.env.NEXT_PUBLIC_ARBITRUM_SEPOLIA_RPC_URL || "https://sepolia-rollup.arbitrum.io/rpc";

// RPC overrides are also applied to the chain definitions (used by wallets and the test connector).
const arbitrumOne = { ...arbitrum, rpcUrls: { default: { http: [arbitrumRpc] } } } as const;
const arbSepolia = { ...arbitrumSepolia, rpcUrls: { default: { http: [sepoliaRpc] } } } as const;

export const wagmiConfig = createConfig({
  chains: [arbSepolia, arbitrumOne],
  connectors: [...walletConnectors, ...testWallet],
  transports: {
    [arbitrum.id]: http(arbitrumRpc),
    [arbitrumSepolia.id]: http(sepoliaRpc),
  },
  ssr: true,
});
