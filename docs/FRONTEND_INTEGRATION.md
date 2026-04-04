# Azoth Protocol — Frontend Integration Guide

> Complete reference for building UIs on top of Azoth Protocol smart contracts.
> All contracts are deployed on **Arbitrum One (chain ID 42161)**.

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Contract Addresses & ABIs](#contract-addresses--abis)
3. [Key Concepts](#key-concepts)
4. [User Flows & Transactions](#user-flows--transactions)
   - [Leveraged LP Position (Open / Close / Reduce)](#1-leveraged-lp-position)
   - [Position Management (Top Up / Pay Down)](#2-position-management)
   - [Stable Lending (Supply / Redeem)](#3-stable-lending-supplying--redeeming)
   - [Liquidations](#4-liquidations)
5. [Preview & Helper Functions](#preview--helper-functions)
6. [Data Reading — AzothLens](#data-reading--azothlens)
7. [Balance & Allowance Utilities](#balance--allowance-utilities)
8. [Number Formatting & Decimals](#number-formatting--decimals)
9. [Error Handling](#error-handling)
10. [Recommended Polling Strategy](#recommended-polling-strategy)

---

## Architecture Overview

```
User (Frontend)
     │
     ▼
 ┌──────────┐   write    ┌───────────┐
 │ AzothHub │ ─────────► │ AzothVault│ ─► AzothALM (Uniswap V3 LP)
 │ (entry)  │            │ (shares)  │ ─► AzothCDP (borrow stable)
 └──────────┘            └───────────┘
     │
     │  read (view calls)
     ▼
 ┌──────────┐
 │AzothLens │  ← single contract for ALL read operations
 └──────────┘
```

**Write path**: Users interact **only** with `AzothHub` for leveraged positions and directly with `AzothCDP` (ERC-4626) for stable lending.

**Read path**: Use `AzothLens` for all data aggregation. For granular reads, call viewer contracts (`HubViewer`, `EngineViewer`, `LendingViewer`) directly.

---

## Contract Addresses & ABIs

| Contract | Role | ABI Source |
|----------|------|------------|
| **AzothHub** | User entry point for leveraged positions | `IAzothHub` |
| **AzothCDP** | ERC-4626 lending vault (one per pool) | `IAzothCDP` + ERC-4626 |
| **AzothLens** | Read-only data aggregator | `IAzothLens` |
| **AzothConfig** | Pool registry & global params | `IAzothConfig` |
| **HubViewer** | Position previews & details | `IHubViewer` |
| **EngineViewer** | ALM engine state per pool | `IEngineViewer` |
| **LendingViewer** | CDP state per pool | `ILendingViewer` |

> Pool-specific addresses (engine, vault, CDP, viewers) are fetched dynamically via `AzothConfig.getPool(poolId)`.

---

## Key Concepts

### Pool ID (`bytes32`)
Every pool is identified by a `bytes32` pool ID. Retrieve all pool IDs:
```solidity
bytes32[] memory ids = config.getAllPoolIds();
```

### WAD (18 decimals)
All USD prices, health factors, and share prices are returned in **WAD format** (18 decimal places). `1e18 = $1.00` or `1.0x`.

### Basis Points (bps)
Ratios like collateral ratio, utilization, APY, and PnL percent are in **basis points**. `10000 bps = 100%`.

### Volatile vs Stable
Each pool pairs a **volatile** token (e.g., WETH, ARB) with a **stable** token (e.g., USDC). The volatile token is `tokenA`, stable is `tokenB` in ALM context.

### Health Factor
A WAD-scaled value. `healthFactor >= 1e18` means the position is healthy. Below `1e18` means liquidatable.

### ALM Token
Internal LP share token minted by `AzothALM` when liquidity is added. Not directly held by users — managed by the Vault/CDP system.

---

## User Flows & Transactions

### 1. Leveraged LP Position

#### 1a. Open Position

**What happens**: User deposits volatile tokens → protocol borrows stable from CDP → both tokens added as LP to Uniswap V3 → ALM shares minted and locked as collateral → vault shares issued to user.

**Prerequisites**:
1. User must hold volatile tokens (e.g., WETH)
2. User must approve `AzothHub` to spend their volatile tokens

**Approval Transaction** (Step 1):
```solidity
// Contract: ERC20 (volatile token, e.g., WETH)
// Function: approve(address spender, uint256 amount)
IERC20(volatileToken).approve(azothHubAddress, volatileAmount);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `spender` | `address` | AzothHub contract address |
| `amount` | `uint256` | Amount to approve (use `type(uint256).max` for infinite approval) |

**Open Transaction** (Step 2):
```solidity
// Contract: AzothHub
// Function: open(bytes32 poolId, uint256 volatileAmount, uint256 minALM)
hub.open(poolId, volatileAmount, minALM);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Target pool identifier |
| `volatileAmount` | `uint256` | Amount of volatile tokens to deposit (in token's native decimals, e.g., 18 for WETH) |
| `minALM` | `uint256` | Minimum ALM tokens to mint (slippage protection, 18 decimals). Set to 0 or use `previewOpen` to calculate |

**Returns**: Nothing (emits `PositionOpened` event)

**Preview before opening** (recommended):
```solidity
// Contract: HubViewer (or AzothLens.hubPreviewOpen)
IHubViewer.OpenPreview memory preview = hubViewer.previewOpen(poolId, volatileAmount);
```

**OpenPreview struct**:
| Field | Type | Description |
|-------|------|-------------|
| `willBorrowStable` | `uint256` | Stable tokens that will be borrowed (stable decimals, e.g., 6 for USDC) |
| `estimatedALM` | `uint256` | ALM tokens expected to mint (18 decimals) |
| `initialCollateralRatioBps` | `uint256` | Starting collateral ratio in bps (e.g., 20000 = 200%) |
| `liquidationPriceUSD` | `uint256` | Volatile token price (WAD) at which position becomes liquidatable |

**Emitted Event**: `PositionOpened`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Position owner |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `volatileIn` | `uint256` | No | Volatile deposited |
| `stableBorrowed` | `uint256` | No | Stable borrowed |
| `almMinted` | `uint256` | No | ALM tokens minted |

---

#### 1b. Close Position (Full Exit)

**What happens**: All vault shares burned → ALM removed from Uniswap → stable debt repaid → remaining volatile returned to user.

**Prerequisites**:
- User must have an open position in the pool
- No additional approvals needed (Hub already controls the shares)

**Transaction**:
```solidity
// Contract: AzothHub
// Function: close(bytes32 poolId, uint256 minVolatileOut)
hub.close(poolId, minVolatileOut);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Pool to close position in |
| `minVolatileOut` | `uint256` | Minimum volatile tokens to receive back (slippage protection, volatile decimals) |

**Preview before closing** (recommended):
```solidity
IHubViewer.ClosePreview memory preview = hubViewer.previewClose(userAddress, poolId);
```

**ClosePreview struct**:
| Field | Type | Description |
|-------|------|-------------|
| `almToBurn` | `uint256` | ALM tokens that will be burned (18 decimals) |
| `estimatedVolatileBack` | `uint256` | Gross volatile tokens from LP removal (volatile decimals) |
| `estimatedStableBack` | `uint256` | Stable tokens from LP removal (stable decimals) |
| `debtToRepay` | `uint256` | Stable debt to repay (stable decimals) |
| `netVolatileAfterDebt` | `uint256` | Net volatile returned after debt repayment (volatile decimals) |
| `pnlVsHolding` | `int256` | PnL vs simply holding the volatile token (WAD, can be negative) |

**Emitted Event**: `PositionClosed`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Position owner |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `volatileOut` | `uint256` | No | Volatile returned to user |
| `stableReturned` | `uint256` | No | Stable from LP removal |
| `debtRepaid` | `uint256` | No | Stable debt that was repaid |

---

#### 1c. Reduce Position (Partial Exit)

**What happens**: A portion of vault shares are burned → proportional ALM removed → proportional debt repaid → remaining volatile returned.

**Prerequisites**:
- User must have an open position
- No additional approvals needed

**Transaction**:
```solidity
// Contract: AzothHub
// Function: reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut)
hub.reduce(poolId, almToRemove, minVolatileOut);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Pool identifier |
| `almToRemove` | `uint256` | Amount of ALM to remove from position (18 decimals). Use `stakeDetails` to see total ALM value |
| `minVolatileOut` | `uint256` | Minimum volatile to receive (slippage protection, volatile decimals) |

**How to calculate `almToRemove`**: Use `hubViewer.stakeDetails(user, poolId)` to get the current `almValueUSD` and `vaultShares`, then calculate the proportion you want to remove.

**Emitted Event**: `PositionReduced`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Position owner |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `almRemoved` | `uint256` | No | ALM tokens removed |
| `volatileOut` | `uint256` | No | Volatile returned |
| `debtRepaid` | `uint256` | No | Proportional debt repaid |
| `almRemaining` | `uint256` | No | ALM still locked |
| `debtRemaining` | `uint256` | No | Remaining debt |

---

### 2. Position Management

#### 2a. Top Up (Add Collateral)

**What happens**: User deposits additional volatile and/or stable tokens → tokens added as LP → new ALM minted and added to collateral → improves health factor.

**Prerequisites**:
1. User must have an existing position
2. Approve `AzothHub` for the volatile token amount (if `amountA > 0`)
3. Approve `AzothHub` for the stable token amount (if `amountB > 0`)

**Approval Transactions** (as needed):
```solidity
IERC20(volatileToken).approve(azothHubAddress, amountA);
IERC20(stableToken).approve(azothHubAddress, amountB);
```

**Transaction**:
```solidity
// Contract: AzothHub
// Function: topUp(bytes32 poolId, uint256 amountA, uint256 amountB)
hub.topUp(poolId, amountA, amountB);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Pool identifier |
| `amountA` | `uint256` | Volatile token amount to add (volatile decimals). Can be 0 |
| `amountB` | `uint256` | Stable token amount to add (stable decimals). Can be 0 |

> At least one of `amountA` or `amountB` must be > 0.

**Emitted Event**: `CollateralBoosted`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Position owner |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `amtA` | `uint256` | No | Volatile added |
| `amtB` | `uint256` | No | Stable added |
| `almMinted` | `uint256` | No | New ALM tokens minted |

---

#### 2b. Pay Down Debt

**What happens**: User repays part or all of their stable debt → reduces borrowed amount → improves health factor.

**Prerequisites**:
1. User must have an existing position with debt
2. Approve `AzothHub` for the stable token amount

**Approval Transaction**:
```solidity
IERC20(stableToken).approve(azothHubAddress, stableAmount);
```

**Transaction**:
```solidity
// Contract: AzothHub
// Function: payDown(bytes32 poolId, uint256 stableAmount)
hub.payDown(poolId, stableAmount);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Pool identifier |
| `stableAmount` | `uint256` | Stable tokens to repay (stable decimals, e.g., 6 for USDC) |

**Emitted Event**: `DebtReduced`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Position owner |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `stableRepaid` | `uint256` | No | Amount repaid |
| `debtRemaining` | `uint256` | No | Remaining debt after repayment |

---

### 3. Stable Lending (Supplying & Redeeming)

The `AzothCDP` contract is an **ERC-4626 vault**. Suppliers deposit stable tokens (e.g., USDC) and receive vault shares. These deposits are lent to leveraged LP users.

#### 3a. Supply Stable Tokens

**Prerequisites**:
1. User must hold stable tokens
2. Approve the `AzothCDP` contract (the lending address for the pool) for the deposit amount

**Get the lending contract address**:
```solidity
IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
address cdpAddress = pool.lending; // This is the ERC-4626 vault
```

**Approval Transaction**:
```solidity
IERC20(stableToken).approve(cdpAddress, depositAmount);
```

**Supply Transaction** (ERC-4626 `deposit`):
```solidity
// Contract: AzothCDP (ERC-4626)
// Function: deposit(uint256 assets, address receiver) returns (uint256 shares)
uint256 shares = IERC4626(cdpAddress).deposit(depositAmount, userAddress);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `assets` | `uint256` | Stable tokens to deposit (stable decimals) |
| `receiver` | `address` | Who receives the vault shares (typically `msg.sender`) |

**Returns**: `uint256 shares` — vault shares minted

**Preview before supplying**:
```solidity
uint256 expectedShares = lendingViewer.previewSupply(depositAmount);
// or via ERC-4626: IERC4626(cdpAddress).previewDeposit(depositAmount);
```

**Emitted Event**: `StableSupplied`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `supplier` | `address` | Yes | Depositor |
| `amount` | `uint256` | No | Stable deposited |
| `shares` | `uint256` | No | Vault shares minted |

---

#### 3b. Redeem (Withdraw) Stable Tokens

**Prerequisites**:
- User must hold CDP vault shares
- No approval needed (user owns the shares directly)

**Redeem Transaction** (ERC-4626 `redeem`):
```solidity
// Contract: AzothCDP (ERC-4626)
// Function: redeem(uint256 shares, address receiver, address owner) returns (uint256 assets)
uint256 stableOut = IERC4626(cdpAddress).redeem(shareAmount, userAddress, userAddress);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `shares` | `uint256` | Vault shares to burn |
| `receiver` | `address` | Who receives the stable tokens |
| `owner` | `address` | Owner of the shares (typically `msg.sender`) |

**Returns**: `uint256 assets` — stable tokens returned

> **Note**: Withdrawals auto-harvest pending fees from the ALM before processing. Suppliers receive both stable tokens (USDC from deposits + earned fees) and volatile tokens (WETH fee share, transferred separately based on share proportion). No need to wait for a keeper harvest.

**Preview before redeeming**:
```solidity
uint256 expectedStable = lendingViewer.previewRedeem(shareAmount);
// or via ERC-4626: IERC4626(cdpAddress).previewRedeem(shareAmount);
```

**Emitted Event**: `StableRedeemed`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `supplier` | `address` | Yes | Redeemer |
| `amount` | `uint256` | No | Stable returned |
| `shares` | `uint256` | No | Shares burned |

---

### 4. Liquidations

**What happens**: A third-party liquidator repays some of an unhealthy position's debt and receives collateral (ALM tokens) at a bonus.

**Prerequisites**:
1. Target position must be liquidatable (`healthFactor < 1e18`)
2. Liquidator must hold stable tokens
3. Liquidator must approve `AzothHub` for the repay amount

**Check if liquidatable**:
```solidity
// Option 1: Via HubViewer
IHubViewer.StakeView memory stake = hubViewer.stakeDetails(targetUser, poolId);
bool canLiquidate = stake.liquidatable; // true if health factor < 1.0

// Option 2: Via LendingViewer
(,,,,, uint256 hf, bool liquidatable) = lendingViewer.debtPosition(targetUser);
```

**Get max repayable amount**:
```solidity
uint256 maxRepay = lendingViewer.maxRepayableForLiquidation(targetUser);
```

**Approval Transaction**:
```solidity
IERC20(stableToken).approve(azothHubAddress, repayAmount);
```

**Liquidation Transaction**:
```solidity
// Contract: AzothHub
// Function: liquidate(bytes32 poolId, address user, uint256 repayAmount)
hub.liquidate(poolId, targetUser, repayAmount);
```

| Parameter | Type | Description |
|-----------|------|-------------|
| `poolId` | `bytes32` | Pool identifier |
| `user` | `address` | Address of the position owner to liquidate |
| `repayAmount` | `uint256` | Stable tokens to repay on behalf of the user (stable decimals). Must be ≤ `maxRepayableForLiquidation` |

**Emitted Event**: `LiquidationTriggered`
| Field | Type | Indexed | Description |
|-------|------|---------|-------------|
| `user` | `address` | Yes | Liquidated user |
| `poolId` | `bytes32` | Yes | Pool identifier |
| `liquidator` | `address` | Yes | Liquidator address |
| `repaid` | `uint256` | No | Stable debt repaid |
| `almSeized` | `uint256` | No | ALM tokens seized by liquidator |

---

## Preview & Helper Functions

These are **view-only** functions (no gas cost) that should be called before every transaction to show the user expected outcomes and enable slippage protection.

### Position Previews (via HubViewer or AzothLens)

| Function | Purpose | When to Use |
|----------|---------|-------------|
| `hubPreviewOpen(poolId, volatileAmount)` | Estimate borrow, ALM, CR, liquidation price | Before `open()` |
| `hubPreviewClose(user, poolId)` | Estimate volatile back, debt repay, PnL | Before `close()` |
| `stakeDetails(user, poolId)` | Full position state including health factor | Position dashboard |
| `allStakes(user)` | All positions across pools | Portfolio page |

### CDP/Lending Previews (via LendingViewer)

| Function | Returns | When to Use |
|----------|---------|-------------|
| `previewSupply(usdcAmount)` → `uint256 shares` | Shares to be minted | Before ERC-4626 `deposit` |
| `previewRedeem(shares)` → `uint256 usdc` | Stable to be returned | Before ERC-4626 `redeem` |
| `sharePrice()` → `uint256` | Price of 1 share in stable units | Display share value |
| `debtPosition(user)` → `(collateralALM, collateralValueUSD, owedStable, owedValueUSD, collateralRatioBps, healthFactor, liquidatable)` | Full debt position | Position health display |
| `liquidationTriggerPrice(user)` → `uint256 priceUSD` | Volatile price at liquidation | Risk indicator |
| `maxRepayableForLiquidation(user)` → `uint256` | Max repayable in a single liquidation | Liquidation UI |
| `borrowerEquityUSD(user)` → `uint256` | Net equity in USD (WAD) | Portfolio value |
| `borrowerEquityInVolatile(user)` → `uint256` | Net equity in volatile tokens | Portfolio value |

### ALM/Engine Previews (via EngineViewer)

| Function | Returns | When to Use |
|----------|---------|-------------|
| `previewDeposit(maxA, maxB)` → `(willMint, willUseA, willUseB)` | Expected ALM mint and token usage | Internal preview |
| `previewWithdraw(burnAmount)` → `(willGetA, willGetB)` | Expected tokens from burning ALM | Internal preview |
| `tokenPriceUSD()` → `uint256` | ALM token price in USD (WAD) | Displaying ALM value |
| `depositRatio()` → `uint256 bPerA` | Current tokenB/tokenA ratio (WAD) | Showing deposit ratio |
| `totalValueUSD()` → `uint256` | Total ALM vault value in USD (WAD) | TVL display |
| `currentTick()` → `int24` | Current Uniswap pool tick | Price display |
| `isRebalanceReady()` → `(bool, string)` | Whether rebalance can execute | Keeper status |

### Vault Previews (via IAzothVault)

| Function | Returns | When to Use |
|----------|---------|-------------|
| `previewDeposit(volatileAmount)` → `uint256 shares` | Vault shares for a given deposit | Before `open()` |
| `previewWithdraw(shares)` → `uint256 volatileOut` | Volatile tokens for burning shares | Before `close()` |
| `sharePrice()` → `uint256` | Price of 1 vault share (WAD) | Display |
| `healthFactor()` → `uint256` | Vault-level health factor (WAD) | Risk monitoring |
| `totalCollateralALM()` → `uint256` | Total ALM locked | Display |
| `totalDebtStable()` → `uint256` | Total stable debt | Display |

---

## Data Reading — AzothLens

The `AzothLens` contract is the **recommended single entry point** for all read operations. It aggregates data from all underlying contracts into convenient structs.

### Protocol-Level Data

#### `protocolSnapshot()` → `ProtocolSnapshot`
Returns protocol-wide aggregates across all pools.

```typescript
// TypeScript example
const snap = await lens.protocolSnapshot();
```

| Field | Type | Description | Display Example |
|-------|------|-------------|-----------------|
| `totalValueLockedUSD` | `uint256` | Total USD value of all LP positions (WAD) | "$12,450,000" |
| `totalStableSupplied` | `uint256` | Total stable deposited by lenders (stable decimals) | "5,000,000 USDC" |
| `totalStableBorrowed` | `uint256` | Total stable borrowed by LP positions (stable decimals) | "3,200,000 USDC" |
| `totalStableAvailable` | `uint256` | Available to borrow (stable decimals) | "1,800,000 USDC" |
| `totalFeesEarnedUSD` | `uint256` | Cumulative fees earned (stable decimals) | "$45,000" |
| `activePools` | `uint256` | Number of active pools | "3" |
| `activePositions` | `uint256` | Total open user positions | "142" |

---

#### `globalConfig()` → `ConfigSnapshot`
Returns all protocol-level parameters.

| Field | Type | Description |
|-------|------|-------------|
| `cdpFeeShareBps` | `uint16` | % of LP fees going to CDP suppliers (bps) |
| `protocolFeeShareBps` | `uint16` | % of LP fees going to treasury (bps) |
| `liquidationThresholdBps` | `uint24` | CR below which liquidation triggers (bps, e.g., 10300 = 103%) |
| `liquidationBonusBps` | `uint16` | Bonus for liquidators (bps, e.g., 500 = 5%) |
| `maxLiquidationCloseBps` | `uint16` | Max debt closeable per liquidation (bps) |
| `rebalanceCooldownSeconds` | `uint32` | Min time between rebalances |
| `twapWindowSeconds` | `uint32` | TWAP observation window |
| `maxTwapDeviationTicks` | `int24` | Max spot-TWAP deviation |
| `minTickMovement` | `int24` | Min tick change to trigger rebalance |
| `maxSwapSlippageBps` | `uint24` | Max slippage during rebalance swaps |
| `maxUtilizationBps` | `uint24` | Max CDP utilization |
| `treasury` | `address` | Treasury address |
| `hub` | `address` | Hub contract address |

---

### Pool-Level Data

#### `allPoolCards()` → `PoolCard[]`
Returns rich summaries for all pools. Ideal for a pool listing page.

#### `poolCard(poolId)` → `PoolCard`
Returns a rich summary for a single pool.

**PoolCard struct**:
| Field | Type | Description | Display Example |
|-------|------|-------------|-----------------|
| `poolId` | `bytes32` | Pool identifier | — |
| `volatile` | `address` | Volatile token address | — |
| `stable` | `address` | Stable token address | — |
| `volatileSymbol` | `string` | Volatile token symbol | "WETH" |
| `stableSymbol` | `string` | Stable token symbol | "USDC" |
| `decimalsVolatile` | `uint8` | Volatile decimals | 18 |
| `decimalsStable` | `uint8` | Stable decimals | 6 |
| `feeTier` | `uint24` | Uniswap fee tier | 500 (0.05%) |
| `engineTVL_USD` | `uint256` | ALM TVL in USD (WAD) | "$4,150,000" |
| `almSupply` | `uint256` | Total ALM tokens minted (18 dec) | "1,000,000" |
| `almPriceUSD` | `uint256` | Price of 1 ALM in USD (WAD) | "$4.15" |
| `currentTick` | `int24` | Current Uniswap pool tick | -198432 |
| `wideRange` | `int24[2]` | [lowerTick, upperTick] wide range | [-201000, -195000] |
| `baseRange` | `int24[2]` | [lowerTick, upperTick] base range | [-199000, -197000] |
| `limitRange` | `int24[2]` | [lowerTick, upperTick] limit range | [-198500, -198000] |
| `wideLiquidity` | `uint128` | Liquidity in wide range | — |
| `baseLiquidity` | `uint128` | Liquidity in base range | — |
| `limitLiquidity` | `uint128` | Liquidity in limit range | — |
| `cdpTotalSupplied` | `uint256` | Total stable supplied to CDP (stable dec) | "2,000,000 USDC" |
| `cdpAvailable` | `uint256` | Available to borrow (stable dec) | "800,000 USDC" |
| `cdpUtilBps` | `uint256` | Utilization rate in bps | 6000 (60%) |
| `cdpSharePrice` | `uint256` | Price of 1 CDP share (stable dec) | 1.02 USDC |
| `cdpFeesEarned` | `uint256` | Cumulative fees earned (stable dec) | "15,000 USDC" |
| `totalDepositsVolatile` | `uint256` | Total volatile deposited by users (volatile dec) | "1,200 WETH" |
| `activeUsers` | `uint256` | Number of active positions | 47 |
| `vaultSharePrice` | `uint256` | Vault share price (WAD) | — |
| `vaultTotalShares` | `uint256` | Total vault shares outstanding | — |
| `vaultTotalCollateralALM` | `uint256` | Total ALM locked as collateral (18 dec) | — |
| `vaultTotalDebtStable` | `uint256` | Total stable debt (stable dec) | — |
| `vaultHealthFactor` | `uint256` | Vault-level health factor (WAD) | — |
| `estimatedLpApyBps` | `uint256` | Estimated LP APY in bps | 1200 (12%) |
| `estimatedSupplyApyBps` | `uint256` | Estimated supply APY in bps | 450 (4.5%) |
| `live` | `bool` | Whether pool is active | true |

---

### User-Level Data

#### `userPortfolio(user)` → `PortfolioEntry[]`
Returns all open leveraged positions for a user.

**PortfolioEntry struct**:
| Field | Type | Description | Display Example |
|-------|------|-------------|-----------------|
| `poolId` | `bytes32` | Pool identifier | — |
| `pairLabel` | `string` | Human-readable pair name | "WETH/USDC" |
| `depositedVolatile` | `uint256` | Original volatile deposited (volatile dec) | "10 WETH" |
| `currentEquityUSD` | `uint256` | Current equity in USD (WAD) | "$18,500" |
| `currentEquityVolatile` | `uint256` | Current equity in volatile tokens | "5.2 WETH" |
| `pnlUSD` | `int256` | Profit/loss in USD (WAD, signed) | "+$2,100" or "-$500" |
| `pnlPercent` | `int256` | PnL as percentage (bps, signed) | 1050 (+10.5%) |
| `collateralRatioBps` | `uint256` | Current collateral ratio (bps) | 15000 (150%) |
| `healthFactor` | `uint256` | Position health (WAD). ≥ 1e18 is healthy | 1.45e18 |
| `liquidatable` | `bool` | Whether position can be liquidated | false |
| `liquidationPriceUSD` | `uint256` | Price at which liquidation triggers (WAD) | "$1,850" |
| `vaultShares` | `uint256` | User's vault shares | — |
| `almValueUSD` | `uint256` | USD value of ALM collateral (WAD) | "$35,000" |
| `debtValueUSD` | `uint256` | USD value of outstanding debt (WAD) | "$16,500" |

---

#### `supplierPositions(user)` → `SupplierView[]`
Returns all CDP lending positions for a user.

**SupplierView struct**:
| Field | Type | Description | Display Example |
|-------|------|-------------|-----------------|
| `poolId` | `bytes32` | Pool identifier | — |
| `pairLabel` | `string` | Pool pair label | "WETH/USDC" |
| `sharesHeld` | `uint256` | CDP vault shares owned | — |
| `shareValueUSD` | `uint256` | USD value of shares (WAD) | "$5,100" |
| `redeemableUSDC` | `uint256` | Stable tokens redeemable (stable dec) | "5,050 USDC" |
| `apyBps` | `uint256` | Estimated APY (bps) | 450 (4.5%) |

---

#### `userPortfolioEntry(user, poolId)` → `PortfolioEntry`
Single position details. Same struct as above.

#### `hubStakeDetails(user, poolId)` → `StakeView`
Detailed stake information including health metrics.

**StakeView struct**:
| Field | Type | Description |
|-------|------|-------------|
| `poolId` | `bytes32` | Pool identifier |
| `volatile` | `address` | Volatile token address |
| `stable` | `address` | Stable token address |
| `volatileSymbol` | `string` | e.g., "WETH" |
| `stableSymbol` | `string` | e.g., "USDC" |
| `depositedVolatile` | `uint256` | Original deposit (volatile dec) |
| `vaultShares` | `uint256` | Vault shares held |
| `openedAt` | `uint48` | Unix timestamp of position open |
| `almValueUSD` | `uint256` | USD value of ALM collateral (WAD) |
| `debtValueUSD` | `uint256` | USD value of debt (WAD) |
| `equityUSD` | `uint256` | Net equity in USD (WAD) |
| `equityInVolatile` | `uint256` | Net equity in volatile tokens |
| `collateralRatioBps` | `uint256` | Collateral ratio (bps) |
| `healthFactor` | `uint256` | Health factor (WAD) |
| `liquidatable` | `bool` | Whether liquidatable |
| `liquidationPrice` | `uint256` | Liquidation trigger price (WAD) |
| `pnlUSD` | `int256` | PnL in USD (WAD, signed) |
| `currentVolatilePrice` | `uint256` | Current volatile price (WAD) |

#### `hubAllStakes(user)` → `StakeView[]`
All stakes across all pools. Same struct as above.

---

### Snapshot Views (Detailed Subsystem Data)

#### `almSnapshot(poolId)` → `ALMSnapshot`
Full ALM engine state including holdings, ranges, fees, and rebalance status.

#### `cdpSnapshot(poolId)` → `CDPSnapshot`
Full CDP state including supply, borrow, utilization, fees, and collateral.

#### `vaultSnapshot(poolId)` → `VaultSnapshot`
Vault state including share price, total shares, collateral, and debt.

#### `userBalances(user, poolId)` → `UserBalances`
All 3 share balances (ALM, CDP, Vault) + USD values for a user in one call.

#### `cdpDebtView(poolId, user)` → `DebtView`
Extended debt position view with liquidation info.

---

### Price Feeds

| Function | Returns | Description |
|----------|---------|-------------|
| `volatilePrice(poolId)` | `uint256` (WAD) | Chainlink USD price for volatile token |
| `stablePrice(poolId)` | `uint256` (WAD) | Chainlink USD price for stable token |
| `spotTick(poolId)` | `int24` | Current Uniswap V3 pool tick |
| `twapTick(poolId)` | `int24` | Time-weighted average tick |

---

## Balance & Allowance Utilities

Before every write transaction, check balances and allowances:

```typescript
// Check volatile token balance
const balance = await volatileToken.balanceOf(userAddress);

// Check existing allowance
const allowance = await volatileToken.allowance(userAddress, hubAddress);

// If allowance < needed amount, request approval
if (allowance < neededAmount) {
  const tx = await volatileToken.approve(hubAddress, ethers.MaxUint256);
  await tx.wait();
}
```

### Token Addresses Per Pool

```typescript
const pool = await config.getPool(poolId);
const volatileToken = pool.volatile;  // e.g., WETH address
const stableToken = pool.stable;      // e.g., USDC address
const cdpAddress = pool.lending;      // For stable supply/redeem
```

### Summary of Approval Requirements

| Transaction | Token to Approve | Spender |
|-------------|-----------------|---------|
| `hub.open()` | Volatile token | AzothHub |
| `hub.close()` | None needed | — |
| `hub.reduce()` | None needed | — |
| `hub.topUp()` | Volatile and/or Stable | AzothHub |
| `hub.payDown()` | Stable token | AzothHub |
| `hub.liquidate()` | Stable token | AzothHub |
| `cdp.deposit()` | Stable token | AzothCDP (lending address) |
| `cdp.redeem()` | None needed | — |

---

## Number Formatting & Decimals

### Rules of Thumb

| Data Type | Decimals | How to Format |
|-----------|----------|---------------|
| Volatile token amounts (WETH, ARB) | 18 | `ethers.formatUnits(value, 18)` |
| Stable token amounts (USDC) | 6 | `ethers.formatUnits(value, 6)` |
| USD prices (WAD) | 18 | `ethers.formatUnits(value, 18)` then format as currency |
| ALM token amounts | 18 | `ethers.formatUnits(value, 18)` |
| Health factor (WAD) | 18 | `ethers.formatUnits(value, 18)` → display as "1.45x" |
| Basis points (bps) | 0 | Divide by 100 to get percentage: `bps / 100` = "%" |
| Collateral ratio (bps) | 0 | `bps / 100` → "150%" |
| PnL percent (bps, signed) | 0 | `bps / 100` → "+10.5%" or "-3.2%" |
| Vault share price (WAD) | 18 | `ethers.formatUnits(value, 18)` |
| CDP share price | stable decimals | `ethers.formatUnits(value, stableDecimals)` |
| Uniswap tick | 0 | Raw integer, convert to price with `1.0001^tick` |

### Converting Tick to Human-Readable Price

```typescript
function tickToPrice(tick: number, decimalsA: number, decimalsB: number): number {
  return Math.pow(1.0001, tick) * Math.pow(10, decimalsA - decimalsB);
}
```

---

## Error Handling

Common revert reasons to handle in UI:

| Error | Cause | User-Facing Message |
|-------|-------|---------------------|
| `ERC20: insufficient allowance` | Missing or insufficient token approval | "Please approve tokens first" |
| Pool not live | Pool is paused or disabled | "This pool is currently inactive" |
| Insufficient liquidity | CDP doesn't have enough stable to lend | "Insufficient lending liquidity" |
| TWAP guard | Price manipulation detected | "Price is currently unstable, try again later" |
| Health factor violation | Operation would make position unhealthy | "This would put your position at risk" |
| Position not liquidatable | Trying to liquidate a healthy position | "Position is not eligible for liquidation" |
| Max utilization exceeded | CDP utilization cap reached | "Lending pool is fully utilized" |
| `Pausable: paused` | Contract is paused | "Protocol is temporarily paused" |

---

## Recommended Polling Strategy

### Dashboard / Portfolio Page
- Poll `userPortfolio(user)` every **15 seconds**
- Poll `allPoolCards()` every **30 seconds**

### Position Detail Page
- Poll `hubStakeDetails(user, poolId)` every **10 seconds**
- Poll `volatilePrice(poolId)` every **10 seconds**

### Lending Page
- Poll `supplierPositions(user)` every **30 seconds**
- Poll `cdpSnapshot(poolId)` every **30 seconds**

### Liquidation Bot / Page
- Poll `protocolSnapshot()` every **30 seconds** for active positions count
- For each at-risk user, poll `debtPosition(user)` every **10 seconds**

### After a Write Transaction
- Wait for tx confirmation
- Immediately refetch the relevant data (don't wait for next poll interval)
- Show a toast/notification with the emitted event data

---

## Quick Reference: Complete Transaction Flow Checklist

### Opening a Position
1. `config.getPool(poolId)` → get `volatile` token address
2. `volatileToken.balanceOf(user)` → check balance
3. `volatileToken.allowance(user, hubAddress)` → check approval
4. If needed: `volatileToken.approve(hubAddress, amount)` → approve
5. `lens.hubPreviewOpen(poolId, amount)` → show preview to user
6. `hub.open(poolId, amount, minALM)` → execute
7. Listen for `PositionOpened` event → show confirmation

### Closing a Position
1. `lens.hubPreviewClose(user, poolId)` → show preview to user
2. `hub.close(poolId, minVolatileOut)` → execute
3. Listen for `PositionClosed` event → show confirmation

### Supplying to Lending
1. `config.getPool(poolId)` → get `lending` (CDP) address and `stable` token
2. `stableToken.balanceOf(user)` → check balance
3. `stableToken.allowance(user, cdpAddress)` → check approval
4. If needed: `stableToken.approve(cdpAddress, amount)` → approve
5. `lendingViewer.previewSupply(amount)` → show expected shares
6. `cdp.deposit(amount, user)` → execute
7. Listen for `StableSupplied` event → show confirmation
