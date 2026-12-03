import type { Metadata } from "next";
import type { ReactNode } from "react";
import "./globals.css";
import { Providers } from "./providers";

export const metadata: Metadata = {
  title: "wstETH/ETH Perp - leva fino a 1000x su Arbitrum",
  description: "Perpetual isolated-margin wstETH/ETH su Arbitrum One e Arbitrum Sepolia",
};

export default function RootLayout({ children }: { children: ReactNode }) {
  return (
    <html lang="it">
      <body>
        <Providers>{children}</Providers>
      </body>
    </html>
  );
}
