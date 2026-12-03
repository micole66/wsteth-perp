import { marketAbi, oracleAbi } from "./abi";

/** Market ABI plus oracle custom errors, so reverts bubbling up from the oracle are decoded by viem. */
export const marketWriteAbi = [...marketAbi, ...oracleAbi.filter((x) => x.type === "error")] as const;
