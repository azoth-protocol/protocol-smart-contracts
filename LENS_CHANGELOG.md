# AzothLens v2 — Changelog & Frontend Integration

## Updated ABI

The updated ABI is at [`abis/AzothLens.json`](abis/AzothLens.json). Replace the old ABI in your frontend.

```ts
import AzothLensABI from './abis/AzothLens.json';
```

---

## What Changed

### 1. New Fields on `PoolOverview` (returned by `getPoolOverview`, `getAllPools`, `getFullPoolData`)

Four new fee-tracking fields were added between `positions` and `cdpAddress`:

| Field | Type | Decimals | Description |
|---|---|---|---|
| `claimedFees0` | `uint256` | 18 (WETH) | Cumulative token0 fees collected across all rebalances/deposits/withdrawals |
| `claimedFees1` | `uint256` | 6 (USDC) | Cumulative token1 fees collected across all rebalances/deposits/withdrawals |
| `unclaimedFees0` | `uint256` | 18 (WETH) | Pending token0 fees accrued in Uniswap V3 positions, not yet collected |
| `unclaimedFees1` | `uint256` | 6 (USDC) | Pending token1 fees accrued in Uniswap V3 positions, not yet collected |

**Claimed** fees increment whenever the ALM collects from the pool (on every rebalance, deposit, or withdraw). **Unclaimed** fees are computed live from Uniswap V3's `feeGrowthInside` accumulators — they represent fees earned since the last collection. After a rebalance, unclaimed resets to ~0 and claimed increases by the same amount.

### 2. New `PositionBreakdown` Struct & Fields on `FullPoolData` (returned by `getFullPoolData`)

Three new fields showing token amounts in each of the ALM's three Uniswap V3 positions:

| Field | Type | Description |
|---|---|---|
| `wide` | `PositionBreakdown` | Wide range position |
| `base` | `PositionBreakdown` | Base (concentrated) range position |
| `limit` | `PositionBreakdown` | Single-sided limit order position |

Each `PositionBreakdown` contains:

| Field | Type | Description |
|---|---|---|
| `tickLower` | `int24` | Lower tick bound |
| `tickUpper` | `int24` | Upper tick bound |
| `liquidity` | `uint128` | Uniswap V3 liquidity units in this position |
| `amount0` | `uint256` | Token0 (WETH) backing this position (18 decimals) |
| `amount1` | `uint256` | Token1 (USDC) backing this position (6 decimals) |

### 3. New Functions: `getActiveVaultPositions` and `getActiveCDPPositions`

| Function | Signature | Returns |
|---|---|---|
| `getActiveVaultPositions` | `getActiveVaultPositions(address user)` | `UserPoolPosition[]` — only pools where user holds vault shares > 0 |
| `getActiveCDPPositions` | `getActiveCDPPositions(address user)` | `SupplierPosition[]` — only pools where user has supplied stables > 0 |

---

## Updated Struct Shapes (TypeScript)

### PoolOverview (updated)

```ts
{
  poolId: bigint,
  active: boolean,
  vault: string,
  volatileAsset: string,
  stableAsset: string,
  volatileSymbol: string,
  stableSymbol: string,
  volatileDecimals: number,
  stableDecimals: number,
  totalAssets: bigint,
  totalShares: bigint,
  totalEquityUSD: bigint,
  collateralRatio: bigint,
  maxDeposit: bigint,
  almAddress: string,
  uniPool: string,
  poolFee: number,
  almTotalSupply: bigint,
  almTotal0: bigint,
  almTotal1: bigint,
  positions: [[int24, int24], [int24, int24], [int24, int24]],
  // --- NEW ---
  claimedFees0: bigint,     // cumulative WETH fees collected
  claimedFees1: bigint,     // cumulative USDC fees collected
  unclaimedFees0: bigint,   // pending WETH fees in Uni V3
  unclaimedFees1: bigint,   // pending USDC fees in Uni V3
  // -----------
  cdpAddress: string,
  totalSupplied: bigint,
  totalBorrowed: bigint,
  availableLiquidity: bigint,
  liquidationCR: bigint,
  liquidationBonus: bigint
}
```

### PositionBreakdown (new)

```ts
{
  tickLower: number,   // int24
  tickUpper: number,   // int24
  liquidity: bigint,   // uint128
  amount0: bigint,     // token0 in this position (18 decimals for WETH)
  amount1: bigint      // token1 in this position (6 decimals for USDC)
}
```

### FullPoolData (updated)

```ts
{
  overview: PoolOverview,
  strategy: StrategyConfig,
  // --- NEW ---
  wide: PositionBreakdown,       // wide range position breakdown
  base: PositionBreakdown,       // base range position breakdown
  limit: PositionBreakdown,      // limit order position breakdown
  // -----------
  volatilePrice: bigint,
  stablePrice: bigint,
  // --- NEW (exchange rates) ---
  vaultSharePrice: bigint,       // 1 vault share = X volatile tokens (WAD). e.g., 1.05e18 = 1 share redeems 1.05 WETH
  almSharePriceUSD: bigint       // 1 ALM share value in USD (WAD). e.g., 4200e18 = $4200 per ALM share
  // ---
}
```

---

## Frontend Integration Examples

### Total Fees Generated

```ts
const overview = await lens.getPoolOverview(poolId);

// Lifetime fees (claimed + unclaimed)
const totalFeesWETH = overview.claimedFees0 + overview.unclaimedFees0;
const totalFeesUSDC = overview.claimedFees1 + overview.unclaimedFees1;

// Convert to USD using prices from getFullPoolData
const data = await lens.getFullPoolData(poolId);
const feesUSD =
  Number(totalFeesWETH) / 1e18 * Number(data.volatilePrice) / 1e18 +
  Number(totalFeesUSDC) / 1e6 * Number(data.stablePrice) / 1e18;
```

### Position Breakdown (Analytics Tab / Pool Detail)

```ts
const data = await lens.getFullPoolData(poolId);

// Wide range
console.log(`Wide: ${data.wide.amount0} WETH + ${data.wide.amount1} USDC`);
console.log(`  Ticks: [${data.wide.tickLower}, ${data.wide.tickUpper}]`);
console.log(`  Liquidity: ${data.wide.liquidity}`);

// Base range
console.log(`Base: ${data.base.amount0} WETH + ${data.base.amount1} USDC`);

// Limit order
console.log(`Limit: ${data.limit.amount0} WETH + ${data.limit.amount1} USDC`);

// Verify: sum ≈ almTotal0 + almTotal1 (plus idle balance)
const sumAmount0 = data.wide.amount0 + data.base.amount0 + data.limit.amount0;
const sumAmount1 = data.wide.amount1 + data.base.amount1 + data.limit.amount1;
```

### Liquidity Distribution Chart

```ts
const data = await lens.getFullPoolData(poolId);

// Calculate USD value of each position
const price0 = Number(data.volatilePrice) / 1e18;
const price1 = Number(data.stablePrice) / 1e18;

const wideUSD = Number(data.wide.amount0) / 1e18 * price0 + Number(data.wide.amount1) / 1e6 * price1;
const baseUSD = Number(data.base.amount0) / 1e18 * price0 + Number(data.base.amount1) / 1e6 * price1;
const limitUSD = Number(data.limit.amount0) / 1e18 * price0 + Number(data.limit.amount1) / 1e6 * price1;
const totalUSD = wideUSD + baseUSD + limitUSD;

// Percentage breakdown for pie/bar chart
const widePct = (wideUSD / totalUSD * 100).toFixed(1);   // e.g., "10.2%"
const basePct = (baseUSD / totalUSD * 100).toFixed(1);   // e.g., "85.3%"
const limitPct = (limitUSD / totalUSD * 100).toFixed(1);  // e.g., "4.5%"
```

### Exchange Rates & APY Calculation

```ts
const data = await lens.getFullPoolData(poolId);

// Vault share price: how much WETH 1 vault share is worth
const vaultSharePriceWETH = Number(data.vaultSharePrice) / 1e18;
// e.g., 1.05 means 1 vault share redeems 1.05 WETH

// ALM share price: USD value of 1 ALM share
const almSharePriceUSD = Number(data.almSharePriceUSD) / 1e18;
// e.g., 4200.50 means 1 ALM share is worth $4,200.50

// APY calculation: snapshot these daily, then:
// const dailyReturn = (almSharePriceToday - almSharePriceYesterday) / almSharePriceYesterday;
// const apy = ((1 + dailyReturn) ** 365 - 1) * 100; // percentage

// Vault APY (leveraged):
// const vaultDailyReturn = (vaultSharePriceToday - vaultSharePriceYesterday) / vaultSharePriceYesterday;
// const vaultAPY = ((1 + vaultDailyReturn) ** 365 - 1) * 100;
// Vault APY > ALM APY due to 2x leverage on fee yield
```

### Active User Positions (Portfolio Page)

```ts
// Vault positions — only non-zero
const vaultPositions = await lens.getActiveVaultPositions(userAddress);
for (const pos of vaultPositions) {
  console.log(`Pool ${pos.poolId}: ${pos.shares} shares, $${pos.equityUSD} equity`);
}

// CDP supply positions — only non-zero
const cdpPositions = await lens.getActiveCDPPositions(userAddress);
for (const pos of cdpPositions) {
  console.log(`Pool ${pos.poolId}: ${pos.supplied} supplied, ${pos.pendingFees} pending fees`);
}
```

---

## Deployment

After upgrading the Transmuter (V3 — fee tracking), redeploy the Lens:

```bash
forge script script/DeployLens.s.sol \
  --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
  --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
```

Then update the Lens address in your frontend constants.
