import type { Config } from "tailwindcss";

const config: Config = {
  content: ["./src/**/*.{ts,tsx}"],
  theme: {
    extend: {
      colors: {
        bg: "#0b0f17",
        panel: "#121826",
        border: "#1f2a3d",
        long: "#16c784",
        short: "#ea3943",
      },
    },
  },
  plugins: [],
};
export default config;
