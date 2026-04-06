import { network } from "hardhat";
import { ethers as ethersLib } from "ethers";
import fs from "fs";
import { config } from "../config.js";
import { V3_POOL } from "../abis/V3_POOL.abi.js";

// ── CSV Parsing ──────────────────────────────────────────────────────────────

interface EventRow {
  blockNumber: number;
  transactionHash: string;
  transactionIndex: number;
  logIndex: number;
  eventName: string;
  args: Record<string, string>;
}

function readEvents(): EventRow[] {
  const raw = fs.readFileSync(config.outputCsv, "utf-8");
  const lines = raw.trim().split("\n").slice(1);
  return lines.map((line) => {
    const parts: string[] = [];
    let i = 0;
    for (let col = 0; col < 5; col++) {
      const next = line.indexOf(",", i);
      parts.push(line.substring(i, next));
      i = next + 1;
    }
    let argsStr = line.substring(i);
    if (argsStr.startsWith('"') && argsStr.endsWith('"')) {
      argsStr = argsStr.slice(1, -1).replace(/""/g, '"');
    }
    return {
      blockNumber: parseInt(parts[0]),
      transactionHash: parts[1],
      transactionIndex: parseInt(parts[2]),
      logIndex: parseInt(parts[3]),
      eventName: parts[4],
      args: JSON.parse(argsStr),
    };
  });
}

// ── ERC20 Deal via Storage Slot ──────────────────────────────────────────────

async function findBalanceSlot(tokenAddress: string, provider: ethersLib.Provider): Promise<number> {
  const probeAddr = "0x" + "dead".padStart(40, "0");
  const testVal = "0x" + (1n).toString(16).padStart(64, "0");
  const snapId = await (provider as any).send("evm_snapshot", []);
  for (let slot = 0; slot < 100; slot++) {
    const key = ethersLib.keccak256(
      ethersLib.AbiCoder.defaultAbiCoder().encode(["address", "uint256"], [probeAddr, slot])
    );
    await (provider as any).send("hardhat_setStorageAt", [tokenAddress, key, testVal]);
    const balData = await (provider as any).send("eth_call", [
      {
        to: tokenAddress,
        data: "0x70a08231" +
          ethersLib.AbiCoder.defaultAbiCoder().encode(["address"], [probeAddr]).slice(2),
      },
      "latest",
    ]);
    if (BigInt(balData) === 1n) {
      await (provider as any).send("evm_revert", [snapId]);
      return slot;
    }
  }
  await (provider as any).send("evm_revert", [snapId]);
  throw new Error(`Could not find balance slot for ${tokenAddress}`);
}

async function deal(
  tokenAddress: string, to: string, amount: bigint, slot: number,
  provider: ethersLib.Provider
) {
  const key = ethersLib.keccak256(
    ethersLib.AbiCoder.defaultAbiCoder().encode(["address", "uint256"], [to, slot])
  );
  const current = await (provider as any).send("eth_getStorageAt", [tokenAddress, key, "latest"]);
  const value = "0x" + (BigInt(current) + amount).toString(16).padStart(64, "0");
  await (provider as any).send("hardhat_setStorageAt", [tokenAddress, key, value]);
}

// ── Block Advancement ────────────────────────────────────────────────────────

async function advanceToBlock(
  targetBlock: number, currentBlock: number, provider: ethersLib.Provider
): Promise<number> {
  const blocksToMine = targetBlock - currentBlock - 1;
  if (blocksToMine > 0) {
    await (provider as any).send("hardhat_mine", ["0x" + blocksToMine.toString(16)]);
  }
  return targetBlock - 1;
}

function groupByBlock(events: EventRow[]): Map<number, EventRow[]> {
  const groups = new Map<number, EventRow[]>();
  for (const e of events) {
    const arr = groups.get(e.blockNumber) ?? [];
    arr.push(e);
    groups.set(e.blockNumber, arr);
  }
  return groups;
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

function renderProgressBar(replayed: number, total: number, failed: number, startTime: number) {
  const pct = replayed / total;
  const barWidth = 30;
  const filled = Math.round(pct * barWidth);
  const bar = "#".repeat(filled) + "-".repeat(barWidth - filled);
  const elapsed = Date.now() - startTime;
  let eta = "calculating...";
  if (pct > 0) {
    const remaining = (elapsed / pct) * (1 - pct);
    eta = formatDuration(Math.round(remaining));
  }
  const failStr = failed > 0 ? `  |  ${failed} failed` : "";
  process.stdout.write(
    `\r  [${bar}] ${(pct * 100).toFixed(1)}%  |  ` +
    `${replayed}/${total} events  |  ` +
    `elapsed ${formatDuration(elapsed)}  |  ` +
    `ETA ${eta}${failStr}   `
  );
}

// ── Main ─────────────────────────────────────────────────────────────────────

async function main() {
  console.log(`Connecting to arbFork (forked at block ${config.fromBlock - 1})...`);
  const { ethers } = await network.connect({ network: "arbFork", chainType: "l1" });
  const provider = ethers.provider;
  const forkBlock = await provider.getBlockNumber();
  console.log(`Fork block: ${forkBlock}`);

  const poolContract = new ethersLib.Contract(config.poolAddress, V3_POOL, provider);
  const token0Addr: string = await poolContract.token0();
  const token1Addr: string = await poolContract.token1();
  console.log(`Token0: ${token0Addr}`);
  console.log(`Token1: ${token1Addr}`);

  console.log("Probing token balance slots...");
  const slot0 = await findBalanceSlot(token0Addr, provider);
  const slot1 = await findBalanceSlot(token1Addr, provider);
  console.log(`  Token0 slot: ${slot0}, Token1 slot: ${slot1}`);

  const slot0Data = await poolContract.slot0();
  console.log(`\nInitial pool state: sqrtPriceX96=${slot0Data.sqrtPriceX96}, tick=${slot0Data.tick}`);

  // Load events first to find all unique addresses
  const events = readEvents();

  // Collect all unique addresses that need ReplayHelper bytecode
  // Mint senders need it for the mintCallback
  // We also add NFT PM for swaps (swapCallback)
  const callbackAddresses = new Set<string>();
  callbackAddresses.add(config.nftManager);
  for (const e of events) {
    if (e.eventName === "Mint") callbackAddresses.add(e.args.sender);
  }

  // Deploy ReplayHelper to get bytecode with correct immutables
  console.log("\nSetting up ReplayHelper...");
  const helperFactory = await ethers.getContractFactory("ReplayHelper");
  const tempHelper = await helperFactory.deploy(config.poolAddress);
  const tempAddr = await tempHelper.getAddress();
  const helperBytecode = await (provider as any).send("eth_getCode", [tempAddr, "latest"]);

  // Overwrite bytecode on all callback addresses + impersonate + fund
  for (const addr of callbackAddresses) {
    await (provider as any).send("hardhat_setCode", [addr, helperBytecode]);
    await (provider as any).send("hardhat_impersonateAccount", [addr]);
    await (provider as any).send("hardhat_setBalance", [addr, "0x56BC75E2D63100000"]);
  }
  console.log(`  ReplayHelper bytecode set on ${callbackAddresses.size} addresses`);

  // Create helper instances keyed by address
  const helpers = new Map<string, typeof tempHelper>();
  for (const addr of callbackAddresses) {
    const h = tempHelper.attach(addr).connect(await provider.getSigner(addr)) as typeof tempHelper;
    helpers.set(addr.toLowerCase(), h);
  }

  // Default helper for swaps (NFT PM)
  const swapHelper = helpers.get(config.nftManager.toLowerCase())!;

  // Also impersonate+fund all unique burn/collect owners (for direct pool calls)
  const impersonated = new Set<string>(
    [...callbackAddresses].map((a) => a.toLowerCase())
  );
  for (const e of events) {
    if (e.eventName === "Burn" || e.eventName === "Collect") {
      const owner = e.args.owner.toLowerCase();
      if (!impersonated.has(owner)) {
        await (provider as any).send("hardhat_impersonateAccount", [e.args.owner]);
        await (provider as any).send("hardhat_setBalance", [e.args.owner, "0x56BC75E2D63100000"]);
        impersonated.add(owner);
      }
    }
  }

  console.log(`\nReplaying ${events.length} events...\n`);

  const blockGroups = groupByBlock(events);
  let currentBlock = forkBlock;
  let replayedCount = 0;
  let failedCount = 0;
  const startTime = Date.now();

  for (const [blockNum, blockEvents] of blockGroups) {
    currentBlock = await advanceToBlock(blockNum, currentBlock, provider);

    for (const event of blockEvents) {
      const { eventName, args } = event;

      try {
        switch (eventName) {
          case "Swap": {
            const amount0 = BigInt(args.amount0);
            const amount1 = BigInt(args.amount1);
            const eventSqrtPrice = BigInt(args.sqrtPriceX96);
            const zeroForOne = amount0 > 0n;
            const callerAddr = config.nftManager;

            if (zeroForOne) {
              await deal(token0Addr, callerAddr, amount0 + 1000n, slot0, provider);
            } else {
              await deal(token1Addr, callerAddr, amount1 + 1000n, slot1, provider);
            }

            const tx = await swapHelper.execSwap(
              args.recipient, zeroForOne,
              zeroForOne ? amount0 : amount1,
              eventSqrtPrice
            );
            await tx.wait();
            currentBlock++;
            break;
          }

          case "Mint": {
            const amount0 = BigInt(args.amount0);
            const amount1 = BigInt(args.amount1);
            const liquidity = BigInt(args.amount);
            const sender = args.sender;

            // Deal tokens to the mint sender (where our callback code lives)
            if (amount0 > 0n) await deal(token0Addr, sender, amount0 + 1000n, slot0, provider);
            if (amount1 > 0n) await deal(token1Addr, sender, amount1 + 1000n, slot1, provider);

            const mintHelper = helpers.get(sender.toLowerCase())!;
            const tx = await mintHelper.execMint(
              parseInt(args.tickLower), parseInt(args.tickUpper), liquidity
            );
            await tx.wait();
            currentBlock++;
            break;
          }

          case "Burn": {
            // Burn directly from the owner — no callback needed
            const owner = args.owner;
            const poolAsSigner = new ethersLib.Contract(
              config.poolAddress, V3_POOL, await provider.getSigner(owner)
            );
            const tx = await poolAsSigner.burn(
              parseInt(args.tickLower), parseInt(args.tickUpper), BigInt(args.amount)
            );
            await tx.wait();
            currentBlock++;
            break;
          }

          case "Collect": {
            // Collect directly from the owner — no callback needed
            const owner = args.owner;
            const poolAsSigner = new ethersLib.Contract(
              config.poolAddress, V3_POOL, await provider.getSigner(owner)
            );
            const tx = await poolAsSigner.collect(
              args.recipient,
              parseInt(args.tickLower), parseInt(args.tickUpper),
              BigInt(args.amount0), BigInt(args.amount1)
            );
            await tx.wait();
            currentBlock++;
            break;
          }

          default:
            break;
        }

        replayedCount++;
      } catch (err: unknown) {
        replayedCount++;
        failedCount++;
      }

      renderProgressBar(replayedCount, events.length, failedCount, startTime);
    }
  }

  const elapsed = formatDuration(Date.now() - startTime);
  const finalSlot0 = await poolContract.slot0();
  console.log(`\n\n═══════════════════════════════════════════════════`);
  console.log(`Replayed ${replayedCount - failedCount}/${events.length} events (${failedCount} failed) in ${elapsed}`);
  console.log(`Final pool state: sqrtPriceX96=${finalSlot0.sqrtPriceX96}, tick=${finalSlot0.tick}`);
  console.log(`═══════════════════════════════════════════════════`);
}

main();
