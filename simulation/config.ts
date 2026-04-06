export const config = {
  rpc: "https://arb-mainnet.g.alchemy.com/v2/y1Fa1Y7JvsDOE5ILzUYdO",
  poolAddress: "0xC6962004f452bE9203591991D15f6b388e09E8D0",
  nftManager: "0xC36442b4a4522E871399CD717aBDD847Ab11FE88",
  fromBlock: 449498392,
  toBlock: 449538392,
  // Max block range per getLogs call (Alchemy limit is 10k for Arbitrum)
  batchSize: 2000,
  // Output paths
  outputCsv: "data/events.csv",
  progressFile: "data/.progress",
};
