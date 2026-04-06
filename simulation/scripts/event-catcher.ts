import { ethers } from "ethers";
import fs from "fs";
import path from "path";
import { config } from "../config.js";
import { V3_POOL } from "../abis/V3_POOL.abi.js";
import { ERC20 } from "../abis/ERC20.abi.js";

// CSV header columns
const CSV_HEADER =
  "blockNumber,transactionHash,transactionIndex,logIndex,eventName,args\n";

// All state-changing events from V3 pool
const EVENT_NAMES = [
  "Swap",
  "Mint",
  "Burn",
  "Collect",
  "CollectProtocol",
  "Flash",
  "Initialize",
  "IncreaseObservationCardinalityNext",
  "SetFeeProtocol",
];

interface ParsedEvent {
  blockNumber: number;
  transactionHash: string;
  transactionIndex: number;
  logIndex: number;
  eventName: string;
  args: Record<string, string>;
}

function ensureDataDir() {
  const dir = path.dirname(config.outputCsv);
  if (!fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }
}

function readProgress(): number | null {
  try {
    if (fs.existsSync(config.progressFile)) {
      const raw = fs.readFileSync(config.progressFile, "utf-8").trim();
      const block = parseInt(raw, 10);
      return isNaN(block) ? null : block;
    }
  } catch {
    // ignore
  }
  return null;
}

function writeProgress(block: number) {
  fs.writeFileSync(config.progressFile, block.toString(), "utf-8");
}

function initCsvIfNeeded() {
  if (!fs.existsSync(config.outputCsv)) {
    fs.writeFileSync(config.outputCsv, CSV_HEADER, "utf-8");
  }
}

function escapeCsvField(value: string): string {
  if (value.includes(",") || value.includes('"') || value.includes("\n")) {
    return `"${value.replace(/"/g, '""')}"`;
  }
  return value;
}

function appendEventsToCsv(events: ParsedEvent[]) {
  const lines = events.map((e) => {
    const argsJson = JSON.stringify(e.args);
    return [
      e.blockNumber,
      e.transactionHash,
      e.transactionIndex,
      e.logIndex,
      e.eventName,
      escapeCsvField(argsJson),
    ].join(",");
  });
  fs.appendFileSync(config.outputCsv, lines.join("\n") + "\n", "utf-8");
}

function parseLogToEvent(
  log: ethers.Log,
  poolInterface: ethers.Interface
): ParsedEvent | null {
  try {
    const parsed = poolInterface.parseLog({
      topics: log.topics as string[],
      data: log.data,
    });
    if (!parsed) return null;
    if (!EVENT_NAMES.includes(parsed.name)) return null;

    // Convert args to a plain object with string values
    const args: Record<string, string> = {};
    const fragment = parsed.fragment;
    for (let i = 0; i < fragment.inputs.length; i++) {
      const input = fragment.inputs[i];
      const val = parsed.args[i];
      args[input.name] = typeof val === "bigint" ? val.toString() : String(val);
    }

    return {
      blockNumber: log.blockNumber,
      transactionHash: log.transactionHash,
      transactionIndex: log.transactionIndex,
      logIndex: log.index,
      eventName: parsed.name,
      args,
    };
  } catch {
    return null;
  }
}

async function fetchTokenInfo(provider: ethers.JsonRpcProvider) {
  const pool = new ethers.Contract(config.poolAddress, V3_POOL, provider);
  const [token0Addr, token1Addr] = await Promise.all([
    pool.token0(),
    pool.token1(),
  ]);

  const token0 = new ethers.Contract(token0Addr, ERC20, provider);
  const token1 = new ethers.Contract(token1Addr, ERC20, provider);
  const [symbol0, symbol1, decimals0, decimals1] = await Promise.all([
    token0.symbol(),
    token1.symbol(),
    token0.decimals(),
    token1.decimals(),
  ]);

  console.log(`Pool: ${config.poolAddress}`);
  console.log(`Token0: ${symbol0} (${token0Addr}) decimals=${decimals0}`);
  console.log(`Token1: ${symbol1} (${token1Addr}) decimals=${decimals1}`);
  console.log("---");
}

// ── Progress Bar ─────────────────────────────────────────────────────────────

function formatDuration(ms: number): string {
  if (ms < 1000) return `${ms}ms`;
  const s = Math.floor(ms / 1000);
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  const rem = s % 60;
  if (m < 60) return `${m}m ${rem}s`;
  const h = Math.floor(m / 60);
  return `${h}h ${m % 60}m`;
}

function renderProgressBar(
  processedBlocks: number,
  totalBlocks: number,
  totalEvents: number,
  startTime: number,
) {
  const pct = processedBlocks / totalBlocks;
  const barWidth = 30;
  const filled = Math.round(pct * barWidth);
  const bar = "#".repeat(filled) + "-".repeat(barWidth - filled);

  const elapsed = Date.now() - startTime;
  let eta = "calculating...";
  if (pct > 0) {
    const remaining = (elapsed / pct) * (1 - pct);
    eta = formatDuration(Math.round(remaining));
  }

  const line =
    `\r  [${bar}] ${(pct * 100).toFixed(1)}%  |  ` +
    `${processedBlocks}/${totalBlocks} blocks  |  ` +
    `${totalEvents} events  |  ` +
    `elapsed ${formatDuration(elapsed)}  |  ` +
    `ETA ${eta}   `;

  process.stdout.write(line);
}

async function main() {
  const provider = new ethers.JsonRpcProvider(config.rpc);
  const poolInterface = new ethers.Interface(V3_POOL);

  ensureDataDir();

  // Fetch and display token info
  await fetchTokenInfo(provider);

  // Determine start block: resume from progress or start fresh
  const lastProcessed = readProgress();
  let startBlock: number;

  if (lastProcessed !== null && lastProcessed >= config.fromBlock) {
    startBlock = lastProcessed + 1;
    console.log(`Resuming from block ${startBlock} (last saved: ${lastProcessed})`);
  } else {
    startBlock = config.fromBlock;
    console.log(`Starting fresh from block ${startBlock}`);
  }

  initCsvIfNeeded();

  if (startBlock > config.toBlock) {
    console.log("All blocks already processed.");
    return;
  }

  const totalBlocks = config.toBlock - startBlock + 1;
  let processedBlocks = 0;
  let totalEvents = 0;
  const startTime = Date.now();

  console.log(`Range: ${startBlock} -> ${config.toBlock} (${totalBlocks} blocks)\n`);

  // Fetch in batches
  let currentFrom = startBlock;
  while (currentFrom <= config.toBlock) {
    const currentTo = Math.min(currentFrom + config.batchSize - 1, config.toBlock);

    try {
      const logs = await provider.getLogs({
        address: config.poolAddress,
        fromBlock: currentFrom,
        toBlock: currentTo,
      });

      // Parse and filter to known events
      const events: ParsedEvent[] = [];
      for (const log of logs) {
        const parsed = parseLogToEvent(log, poolInterface);
        if (parsed) events.push(parsed);
      }

      // Events are already ordered by block/logIndex from the RPC
      if (events.length > 0) {
        appendEventsToCsv(events);
        totalEvents += events.length;
      }

      // Save progress
      writeProgress(currentTo);
      processedBlocks += currentTo - currentFrom + 1;

      renderProgressBar(processedBlocks, totalBlocks, totalEvents, startTime);

      currentFrom = currentTo + 1;
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);

      // Check if it's an RPC/network error
      if (
        message.includes("TIMEOUT") ||
        message.includes("rate limit") ||
        message.includes("429") ||
        message.includes("502") ||
        message.includes("503") ||
        message.includes("ECONNREFUSED") ||
        message.includes("ENOTFOUND") ||
        message.includes("server error") ||
        message.includes("missing response")
      ) {
        console.error(`\n\n[RPC ERROR] ${message}`);
        console.error(
          `Stopped at block ${currentFrom - 1}. Run again to resume.`
        );
        process.exit(1);
      }

      // For other errors (e.g. block range too large), try smaller batch
      if (config.batchSize > 100) {
        console.warn(
          `\nError fetching ${currentFrom}-${currentTo}, retrying with smaller batch...`
        );
        config.batchSize = Math.floor(config.batchSize / 2);
        continue;
      }

      // Unrecoverable
      console.error(`\n\n[ERROR] ${message}`);
      console.error(
        `Stopped at block ${currentFrom - 1}. Run again to resume.`
      );
      process.exit(1);
    }
  }

  const elapsed = formatDuration(Date.now() - startTime);
  console.log(`\n\nDone! ${totalEvents} events saved to ${config.outputCsv} (${elapsed})`);
}

main();
