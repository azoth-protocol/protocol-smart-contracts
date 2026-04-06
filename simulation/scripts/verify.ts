/**
 * Runs the full replay on a fresh fork, then compares local state
 * against mainnet at toBlock.
 */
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

// ── ERC20 Deal ───────────────────────────────────────────────────────────────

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
        data: "0x70a08231" + ethersLib.AbiCoder.defaultAbiCoder().encode(["address"], [probeAddr]).slice(2),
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

async function deal(tokenAddress: string, to: string, amount: bigint, slot: number, provider: ethersLib.Provider) {
  const key = ethersLib.keccak256(
    ethersLib.AbiCoder.defaultAbiCoder().encode(["address", "uint256"], [to, slot])
  );
  const current = await (provider as any).send("eth_getStorageAt", [tokenAddress, key, "latest"]);
  const value = "0x" + (BigInt(current) + amount).toString(16).padStart(64, "0");
  await (provider as any).send("hardhat_setStorageAt", [tokenAddress, key, value]);
}

async function advanceToBlock(targetBlock: number, currentBlock: number, provider: ethersLib.Provider): Promise<number> {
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

// ── Main ─────────────────────────────────────────────────────────────────────

async function main() {
  // ─── Step 1: Replay ────────────────────────────────────────────────────────
  console.log("═══ REPLAY ═══\n");

  const { ethers } = await network.connect({ network: "arbFork", chainType: "l1" });
  const provider = ethers.provider;

  const poolContract = new ethersLib.Contract(config.poolAddress, V3_POOL, provider);
  const token0Addr: string = await poolContract.token0();
  const token1Addr: string = await poolContract.token1();

  const slot0Num = await findBalanceSlot(token0Addr, provider);
  const slot1Num = await findBalanceSlot(token1Addr, provider);
  console.log(`Token0 (${token0Addr}) balance slot: ${slot0Num}`);
  console.log(`Token1 (${token1Addr}) balance slot: ${slot1Num}`);

  const events = readEvents();

  // Collect all unique addresses that need ReplayHelper bytecode (for callbacks)
  const callbackAddresses = new Set<string>();
  callbackAddresses.add(config.nftManager);
  for (const e of events) {
    if (e.eventName === "Mint") callbackAddresses.add(e.args.sender);
  }

  // Deploy ReplayHelper, get bytecode, overwrite all callback addresses
  const helperFactory = await ethers.getContractFactory("ReplayHelper");
  const tempHelper = await helperFactory.deploy(config.poolAddress);
  const tempAddr = await tempHelper.getAddress();
  const helperBytecode = await (provider as any).send("eth_getCode", [tempAddr, "latest"]);

  for (const addr of callbackAddresses) {
    await (provider as any).send("hardhat_setCode", [addr, helperBytecode]);
    await (provider as any).send("hardhat_impersonateAccount", [addr]);
    await (provider as any).send("hardhat_setBalance", [addr, "0x56BC75E2D63100000"]);
  }
  console.log(`ReplayHelper bytecode set on ${callbackAddresses.size} addresses`);

  // Create helper instances
  const helpers = new Map<string, typeof tempHelper>();
  for (const addr of callbackAddresses) {
    const h = tempHelper.attach(addr).connect(await provider.getSigner(addr)) as typeof tempHelper;
    helpers.set(addr.toLowerCase(), h);
  }
  const swapHelper = helpers.get(config.nftManager.toLowerCase())!;

  // Impersonate+fund all unique burn/collect owners
  const impersonated = new Set<string>([...callbackAddresses].map((a) => a.toLowerCase()));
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

  console.log(`Replaying ${events.length} events...\n`);

  const blockGroups = groupByBlock(events);
  let currentBlock = await provider.getBlockNumber();
  let replayed = 0;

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
              await deal(token0Addr, callerAddr, amount0 + 1000n, slot0Num, provider);
            } else {
              await deal(token1Addr, callerAddr, amount1 + 1000n, slot1Num, provider);
            }
            const tx = await swapHelper.execSwap(
              args.recipient, zeroForOne,
              zeroForOne ? amount0 : amount1,
              eventSqrtPrice
            );
            await tx.wait();
            currentBlock++;
            replayed++;
            break;
          }
          case "Mint": {
            const amount0 = BigInt(args.amount0);
            const amount1 = BigInt(args.amount1);
            const sender = args.sender;
            if (amount0 > 0n) await deal(token0Addr, sender, amount0 + 1000n, slot0Num, provider);
            if (amount1 > 0n) await deal(token1Addr, sender, amount1 + 1000n, slot1Num, provider);
            const mintHelper = helpers.get(sender.toLowerCase())!;
            const tx = await mintHelper.execMint(parseInt(args.tickLower), parseInt(args.tickUpper), BigInt(args.amount));
            await tx.wait();
            currentBlock++;
            replayed++;
            break;
          }
          case "Burn": {
            const poolAsSigner = new ethersLib.Contract(
              config.poolAddress, V3_POOL, await provider.getSigner(args.owner)
            );
            const tx = await poolAsSigner.burn(parseInt(args.tickLower), parseInt(args.tickUpper), BigInt(args.amount));
            await tx.wait();
            currentBlock++;
            replayed++;
            break;
          }
          case "Collect": {
            const poolAsSigner = new ethersLib.Contract(
              config.poolAddress, V3_POOL, await provider.getSigner(args.owner)
            );
            const tx = await poolAsSigner.collect(
              args.recipient, parseInt(args.tickLower), parseInt(args.tickUpper),
              BigInt(args.amount0), BigInt(args.amount1)
            );
            await tx.wait();
            currentBlock++;
            replayed++;
            break;
          }
          default:
            replayed++;
            break;
        }
      } catch (err: unknown) {
        const msg = err instanceof Error ? err.message : String(err);
        console.error(`  ✗ ${eventName} FAILED: ${msg}`);
      }
    }
  }

  console.log(`Replayed ${replayed}/${events.length} events`);

  // ─── Step 2: Compare ───────────────────────────────────────────────────────
  console.log("\n═══ VERIFICATION ═══\n");

  const mainnetProvider = new ethersLib.JsonRpcProvider(config.rpc);
  const mainnetPool = new ethersLib.Contract(config.poolAddress, V3_POOL, mainnetProvider);
  const targetBlock = config.toBlock;

  console.log(`Comparing local replay vs mainnet at block ${targetBlock}\n`);

  const [localSlot0, mainnetSlot0] = await Promise.all([
    poolContract.slot0(), mainnetPool.slot0({ blockTag: targetBlock }),
  ]);
  const [localLiq, mainnetLiq] = await Promise.all([
    poolContract.liquidity(), mainnetPool.liquidity({ blockTag: targetBlock }),
  ]);
  const [localFG0, mainnetFG0, localFG1, mainnetFG1] = await Promise.all([
    poolContract.feeGrowthGlobal0X128(), mainnetPool.feeGrowthGlobal0X128({ blockTag: targetBlock }),
    poolContract.feeGrowthGlobal1X128(), mainnetPool.feeGrowthGlobal1X128({ blockTag: targetBlock }),
  ]);

  const balAbi = ["function balanceOf(address) view returns (uint256)"];
  const localT0 = new ethersLib.Contract(token0Addr, balAbi, ethers.provider);
  const localT1 = new ethersLib.Contract(token1Addr, balAbi, ethers.provider);
  const mainnetT0 = new ethersLib.Contract(token0Addr, balAbi, mainnetProvider);
  const mainnetT1 = new ethersLib.Contract(token1Addr, balAbi, mainnetProvider);

  const [localBal0, mainnetBal0, localBal1, mainnetBal1] = await Promise.all([
    localT0.balanceOf(config.poolAddress), mainnetT0.balanceOf(config.poolAddress, { blockTag: targetBlock }),
    localT1.balanceOf(config.poolAddress), mainnetT1.balanceOf(config.poolAddress, { blockTag: targetBlock }),
  ]);

  const rows: [string, string, string, string][] = [
    ["Field", "Mainnet", "Local (replay)", "Match?"],
    ["───", "───", "───", "───"],
    ["sqrtPriceX96", mainnetSlot0.sqrtPriceX96.toString(), localSlot0.sqrtPriceX96.toString(),
      mainnetSlot0.sqrtPriceX96 === localSlot0.sqrtPriceX96 ? "YES" : "NO"],
    ["tick", mainnetSlot0.tick.toString(), localSlot0.tick.toString(),
      mainnetSlot0.tick === localSlot0.tick ? "YES" : "NO"],
    ["liquidity", mainnetLiq.toString(), localLiq.toString(),
      mainnetLiq === localLiq ? "YES" : "NO"],
    ["feeGrowthGlobal0X128", mainnetFG0.toString(), localFG0.toString(),
      mainnetFG0 === localFG0 ? "YES" : "NO"],
    ["feeGrowthGlobal1X128", mainnetFG1.toString(), localFG1.toString(),
      mainnetFG1 === localFG1 ? "YES" : "NO"],
    ["pool token0 bal", mainnetBal0.toString(), localBal0.toString(),
      mainnetBal0 === localBal0 ? "YES" : "NO"],
    ["pool token1 bal", mainnetBal1.toString(), localBal1.toString(),
      mainnetBal1 === localBal1 ? "YES" : "NO"],
  ];

  const widths = rows[0].map((_, col) => Math.max(...rows.map((r) => r[col].length)));
  for (const row of rows) {
    console.log(row.map((cell, i) => cell.padEnd(widths[i])).join("  "));
  }

  console.log("\n── Deltas (local - mainnet) ──");
  const priceDiff = localSlot0.sqrtPriceX96 - mainnetSlot0.sqrtPriceX96;
  if (priceDiff !== 0n) {
    const pctDiff = Number((priceDiff * 1000000n) / mainnetSlot0.sqrtPriceX96) / 10000;
    console.log(`  sqrtPriceX96: ${priceDiff} (${pctDiff}%)`);
  }
  const liqDiff = localLiq - mainnetLiq;
  if (liqDiff !== 0n) console.log(`  liquidity: ${liqDiff}`);
  const bal0Diff = localBal0 - mainnetBal0;
  if (bal0Diff !== 0n) console.log(`  token0 balance: ${bal0Diff} wei`);
  const bal1Diff = localBal1 - mainnetBal1;
  if (bal1Diff !== 0n) console.log(`  token1 balance: ${bal1Diff} wei`);
  const fg0Diff = localFG0 - mainnetFG0;
  if (fg0Diff !== 0n) console.log(`  feeGrowthGlobal0X128: ${fg0Diff}`);
  const fg1Diff = localFG1 - mainnetFG1;
  if (fg1Diff !== 0n) console.log(`  feeGrowthGlobal1X128: ${fg1Diff}`);

  const matchCount = rows.slice(2).filter((r) => r[3] === "YES").length;
  console.log(`\n${matchCount}/${rows.length - 2} fields match exactly.`);
}

main();
