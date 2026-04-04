# Azoth Protocol — Backend Integration Guide

> Complete reference for indexing events, monitoring state, and integrating Azoth Protocol smart contracts into backend services.
> All contracts are deployed on **Arbitrum One (chain ID 42161)**.

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Contract Addresses & Resolution](#contract-addresses--resolution)
3. [Events Reference](#events-reference)
   - [AzothHub Events](#azothhub-events)
   - [AzothCDP Events](#azothcdp-events)
   - [AzothALM Events](#azothalm-events)
   - [AzothConfig Events](#azothconfig-events)
   - [AzothVault Events](#azothvault-events)
4. [Read Functions Reference](#read-functions-reference)
   - [AzothConfig (Registry)](#azothconfig-registry)
   - [AzothLens (Aggregator)](#azothlens-aggregator)
   - [HubViewer](#hubviewer)
   - [LendingViewer](#lendingviewer)
   - [EngineViewer](#engineviewer)
   - [AzothHub](#azothhub)
   - [AzothCDP](#azothcdp)
   - [AzothVault](#azothvault)
   - [AzothALM](#azothalm)
5. [Indexing Strategy](#indexing-strategy)
6. [Health Monitoring & Liquidation Detection](#health-monitoring--liquidation-detection)
7. [Fee Tracking](#fee-tracking)
8. [Number Formats & Conversions](#number-formats--conversions)
9. [Subgraph / Indexer Schema Suggestions](#subgraph--indexer-schema-suggestions)

---

## Architecture Overview

```
                    ┌─────────────┐
                    │ AzothConfig │  ← Pool registry, global params
                    └──────┬──────┘
                           │
            ┌──────────────┼──────────────┐
            ▼              ▼              ▼
      ┌──────────┐  ┌───────────┐  ┌──────────┐
      │ AzothHub │  │ AzothCDP  │  │ AzothALM │
      │ (entry)  │  │ (lending) │  │ (engine) │
      └────┬─────┘  └───────────┘  └──────────┘
           │              ▲              ▲
           ▼              │              │
      ┌───────────┐       │              │
      │ AzothVault│───────┴──────────────┘
      │ (shares)  │
      └───────────┘
```

**Key relationships**:
- **AzothConfig** is the central registry. It maps pool IDs to all contract addresses (engine, lending, vault, viewers).
- **AzothHub** is the user-facing write contract (UUPS proxy). All user position operations go through it.
- **AzothVault** (one per pool) manages the borrow-LP-lock cycle. Called by Hub internally.
- **AzothCDP** (one per pool) is the ERC-4626 lending vault. Users interact with it directly for supplying stable tokens.
- **AzothALM** (one per pool) manages Uniswap V3 liquidity positions. Called by Vault and CDP internally.

> Each pool has its own set of `AzothVault`, `AzothCDP`, `AzothALM`, `EngineViewer`, and `LendingViewer` instances.

---

## Contract Addresses & Resolution

### Getting Pool Contracts Dynamically

All pool-specific contract addresses are resolved via `AzothConfig`:

```solidity
// Get all pool IDs
bytes32[] memory poolIds = config.getAllPoolIds();

// Get full pool entry (all addresses)
IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
```

**PoolEntry struct**:
| Field | Type | Description |
|-------|------|-------------|
| `engine` | `address` | AzothALM instance for this pool |
| `lending` | `address` | AzothCDP instance for this pool |
| `engineViewer` | `address` | EngineViewer instance |
| `lendingViewer` | `address` | LendingViewer instance |
| `vault` | `address` | AzothVault instance |
| `uniPool` | `address` | Uniswap V3 pool address |
| `volatile` | `address` | Volatile token (tokenA) address |
| `stable` | `address` | Stable token (tokenB) address |
| `feedVolatile` | `address` | Chainlink price feed for volatile token |
| `feedStable` | `address` | Chainlink price feed for stable token |
| `decimalsVolatile` | `uint8` | Volatile token decimals (e.g., 18) |
| `decimalsStable` | `uint8` | Stable token decimals (e.g., 6) |
| `tickSpacing` | `int24` | Uniswap pool tick spacing |
| `wideRangeTicks` | `int24` | Wide range width in ticks |
| `baseRangeTicks` | `int24` | Base range width in ticks |
| `limitRangeTicks` | `int24` | Limit range width in ticks |
| `wideWeightBps` | `uint24` | Wide range liquidity weight (bps) |
| `live` | `bool` | Whether pool is active |

### Reverse Lookups

```solidity
// Map engine address → pool ID
bytes32 poolId = config.engineToPool(engineAddress);

// Map lending address → pool ID
bytes32 poolId = config.lendingToPool(lendingAddress);
```

---

## Events Reference

### AzothHub Events

Events emitted by the Hub proxy contract when users open, close, reduce, top up, pay down, or get liquidated.

---

#### `PositionOpened`

Emitted when a user opens a new leveraged LP position.

```solidity
event PositionOpened(
    address indexed user,
    bytes32 indexed poolId,
    uint256 volatileIn,
    uint256 stableBorrowed,
    uint256 almMinted
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | User who opened the position |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `volatileIn` | `uint256` | No | Volatile tokens deposited by user (volatile token decimals) |
| `stableBorrowed` | `uint256` | No | Stable tokens borrowed from CDP (stable token decimals) |
| `almMinted` | `uint256` | No | ALM tokens minted and locked as collateral (18 decimals) |

**Topic signature**: `PositionOpened(address,bytes32,uint256,uint256,uint256)`

**Backend use cases**:
- Record new position in positions table
- Calculate initial leverage ratio: `(volatileIn_USD + stableBorrowed_USD) / volatileIn_USD`
- Track total deposits per pool
- Send notification to user

---

#### `PositionClosed`

Emitted when a user fully closes their position.

```solidity
event PositionClosed(
    address indexed user,
    bytes32 indexed poolId,
    uint256 volatileOut,
    uint256 stableReturned,
    uint256 debtRepaid
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | User who closed the position |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `volatileOut` | `uint256` | No | Volatile tokens returned to user (volatile decimals) |
| `stableReturned` | `uint256` | No | Stable tokens received from LP removal (stable decimals) |
| `debtRepaid` | `uint256` | No | Stable debt that was repaid (stable decimals) |

**Backend use cases**:
- Mark position as closed
- Calculate realized PnL: compare `volatileOut` to original `volatileIn`
- Update pool statistics
- Archive position data

---

#### `PositionReduced`

Emitted when a user partially exits their position.

```solidity
event PositionReduced(
    address indexed user,
    bytes32 indexed poolId,
    uint256 almRemoved,
    uint256 volatileOut,
    uint256 debtRepaid,
    uint256 almRemaining,
    uint256 debtRemaining
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | Position owner |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `almRemoved` | `uint256` | No | ALM tokens removed from collateral (18 decimals) |
| `volatileOut` | `uint256` | No | Volatile returned to user (volatile decimals) |
| `debtRepaid` | `uint256` | No | Proportional debt repaid (stable decimals) |
| `almRemaining` | `uint256` | No | ALM still locked as collateral (18 decimals) |
| `debtRemaining` | `uint256` | No | Remaining debt (stable decimals) |

**Backend use cases**:
- Update position size
- Track partial withdrawal history
- Recalculate leverage metrics

---

#### `CollateralBoosted`

Emitted when a user adds collateral to an existing position.

```solidity
event CollateralBoosted(
    address indexed user,
    bytes32 indexed poolId,
    uint256 amtA,
    uint256 amtB,
    uint256 almMinted
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | Position owner |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `amtA` | `uint256` | No | Volatile tokens added (volatile decimals) |
| `amtB` | `uint256` | No | Stable tokens added (stable decimals) |
| `almMinted` | `uint256` | No | New ALM minted and added to collateral (18 decimals) |

**Backend use cases**:
- Update position collateral amount
- Recalculate health factor
- Track top-up history

---

#### `DebtReduced`

Emitted when a user repays stable debt.

```solidity
event DebtReduced(
    address indexed user,
    bytes32 indexed poolId,
    uint256 stableRepaid,
    uint256 debtRemaining
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | Position owner |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `stableRepaid` | `uint256` | No | Stable tokens repaid (stable decimals) |
| `debtRemaining` | `uint256` | No | Remaining debt (stable decimals) |

**Backend use cases**:
- Update position debt amount
- Recalculate health factor
- Track repayment history

---

#### `LiquidationTriggered`

Emitted when a position is liquidated.

```solidity
event LiquidationTriggered(
    address indexed user,
    bytes32 indexed poolId,
    address indexed liquidator,
    uint256 repaid,
    uint256 almSeized
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | User whose position was liquidated |
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `liquidator` | `address` | **Yes** | Address that executed the liquidation |
| `repaid` | `uint256` | No | Stable debt repaid by liquidator (stable decimals) |
| `almSeized` | `uint256` | No | ALM collateral seized by liquidator (18 decimals) |

**Backend use cases**:
- Record liquidation event
- Update position state (may still have remaining debt/collateral)
- Track liquidator profitability
- Send alert to user
- Monitor protocol health

---

#### `PoolLaunched`

Emitted when a new pool is initialized via Hub.

```solidity
event PoolLaunched(
    bytes32 indexed poolId,
    address uniPool,
    address engine,
    address lending
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `poolId` | `bytes32` | **Yes** | New pool identifier |
| `uniPool` | `address` | No | Uniswap V3 pool address |
| `engine` | `address` | No | AzothALM address for this pool |
| `lending` | `address` | No | AzothCDP address for this pool |

---

### AzothCDP Events

Events emitted by each pool's CDP/lending contract.

---

#### `StableSupplied`

Emitted when a lender deposits stable tokens.

```solidity
event StableSupplied(
    address indexed supplier,
    uint256 amount,
    uint256 shares
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `supplier` | `address` | **Yes** | Lender address |
| `amount` | `uint256` | No | Stable tokens deposited (stable decimals) |
| `shares` | `uint256` | No | ERC-4626 vault shares minted |

**Backend use cases**:
- Track supplier deposits
- Update TVL metrics
- Calculate APY from share price changes

---

#### `StableRedeemed`

Emitted when a lender withdraws stable tokens.

```solidity
event StableRedeemed(
    address indexed supplier,
    uint256 amount,
    uint256 shares
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `supplier` | `address` | **Yes** | Lender address |
| `amount` | `uint256` | No | Stable tokens returned (stable decimals) |
| `shares` | `uint256` | No | Vault shares burned |

**Backend use cases**:
- Track supplier withdrawals
- Update TVL metrics

---

#### `DebtOpened`

Emitted when the Vault borrows stable on behalf of a user.

```solidity
event DebtOpened(
    address indexed borrower,
    uint256 stableAmount
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower address (typically the Vault contract) |
| `stableAmount` | `uint256` | No | Stable tokens borrowed (stable decimals) |

**Backend use cases**:
- Track borrowing activity
- Update utilization metrics
- Note: `borrower` is the Vault address, not the end user

---

#### `DebtSettled`

Emitted when debt is repaid.

```solidity
event DebtSettled(
    address indexed borrower,
    uint256 stableAmount,
    uint256 remaining
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower address (typically the Vault contract) |
| `stableAmount` | `uint256` | No | Stable repaid (stable decimals) |
| `remaining` | `uint256` | No | Remaining debt (stable decimals) |

---

#### `CollateralLocked`

Emitted when ALM tokens are locked as collateral.

```solidity
event CollateralLocked(
    address indexed borrower,
    uint256 almAmount,
    uint256 total
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower address |
| `almAmount` | `uint256` | No | ALM tokens locked (18 decimals) |
| `total` | `uint256` | No | Total collateral after locking (18 decimals) |

---

#### `CollateralUnlocked`

Emitted when ALM collateral is released.

```solidity
event CollateralUnlocked(
    address indexed borrower,
    uint256 almAmount,
    uint256 remaining
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower address |
| `almAmount` | `uint256` | No | ALM tokens unlocked (18 decimals) |
| `remaining` | `uint256` | No | Remaining collateral (18 decimals) |

---

#### `CollateralBoosted`

Emitted when tokens are deposited as LP and added as collateral.

```solidity
event CollateralBoosted(
    address indexed borrower,
    uint256 amtA,
    uint256 amtB,
    uint256 almMinted
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower address |
| `amtA` | `uint256` | No | TokenA (volatile) added |
| `amtB` | `uint256` | No | TokenB (stable) added |
| `almMinted` | `uint256` | No | ALM minted and locked (18 decimals) |

---

#### `PositionSeized`

Emitted during liquidation at the CDP level.

```solidity
event PositionSeized(
    address indexed borrower,
    address indexed liquidator,
    uint256 repaid,
    uint256 almTaken,
    uint256 debtLeft,
    uint256 collateralLeft
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Liquidated borrower |
| `liquidator` | `address` | **Yes** | Liquidator address |
| `repaid` | `uint256` | No | Stable debt repaid (stable decimals) |
| `almTaken` | `uint256` | No | ALM seized (18 decimals) |
| `debtLeft` | `uint256` | No | Remaining debt (stable decimals) |
| `collateralLeft` | `uint256` | No | Remaining collateral (18 decimals) |

**Backend use cases**:
- More detailed liquidation tracking than Hub-level event
- Track remaining position state after partial liquidation

---

#### `BadDebt`

Emitted when a position's debt exceeds its collateral value (socialized loss).

```solidity
event BadDebt(
    address indexed borrower,
    uint256 amount
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `borrower` | `address` | **Yes** | Borrower with bad debt |
| `amount` | `uint256` | No | Bad debt amount (stable decimals) |

**Backend use cases**:
- **Critical alert** — bad debt impacts all suppliers
- Track protocol solvency
- Trigger emergency notifications

---

#### `FeesHarvested`

Emitted when CDP fees are collected from the ALM engine.

```solidity
event FeesHarvested(
    uint256 feeA,
    uint256 feeB,
    uint256 stableEquivalent
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `feeA` | `uint256` | No | Volatile fees harvested (volatile decimals) |
| `feeB` | `uint256` | No | Stable fees harvested (stable decimals) |
| `stableEquivalent` | `uint256` | No | Total value in stable terms (stable decimals) |

**Backend use cases**:
- Track fee revenue
- Calculate APY for suppliers
- Monitor fee accrual rate

> **Note**: `FeesHarvested` is emitted both when the keeper calls `harvestFees()` and automatically on every CDP withdrawal/redeem. The CDP share price (`totalAssets`) already reflects uncollected V3 fees via oracle pricing, so APY calculations based on `sharePrice()` are accurate in real-time without waiting for harvest events.

---

### AzothALM Events

Events emitted by each pool's ALM engine contract.

---

#### `LiquidityAdded`

Emitted when liquidity is added to Uniswap V3 via the ALM.

```solidity
event LiquidityAdded(
    address indexed sender,
    address indexed recipient,
    uint256 minted,
    uint256 usedA,
    uint256 usedB
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `sender` | `address` | **Yes** | Contract that initiated the add (typically Vault or CDP) |
| `recipient` | `address` | **Yes** | Who receives the ALM tokens |
| `minted` | `uint256` | No | ALM tokens minted (18 decimals) |
| `usedA` | `uint256` | No | TokenA (volatile) used (volatile decimals) |
| `usedB` | `uint256` | No | TokenB (stable) used (stable decimals) |

---

#### `LiquidityRemoved`

Emitted when liquidity is removed from Uniswap V3 via the ALM.

```solidity
event LiquidityRemoved(
    address indexed sender,
    address indexed recipient,
    uint256 burned,
    uint256 gotA,
    uint256 gotB
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `sender` | `address` | **Yes** | Contract that initiated the removal |
| `recipient` | `address` | **Yes** | Who receives the tokens |
| `burned` | `uint256` | No | ALM tokens burned (18 decimals) |
| `gotA` | `uint256` | No | TokenA (volatile) received (volatile decimals) |
| `gotB` | `uint256` | No | TokenB (stable) received (stable decimals) |

---

#### `RangesUpdated`

Emitted when the ALM rebalances and sets new tick ranges.

```solidity
event RangesUpdated(
    int24 tick,
    int24 wL,
    int24 wU,
    int24 bL,
    int24 bU,
    int24 lL,
    int24 lU
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `tick` | `int24` | No | Current tick at time of rebalance |
| `wL` | `int24` | No | Wide range lower tick |
| `wU` | `int24` | No | Wide range upper tick |
| `bL` | `int24` | No | Base range lower tick |
| `bU` | `int24` | No | Base range upper tick |
| `lL` | `int24` | No | Limit range lower tick |
| `lU` | `int24` | No | Limit range upper tick |

**Backend use cases**:
- Track range history for analytics
- Calculate range efficiency
- Monitor rebalance frequency

---

#### `FeeSplit`

Emitted when pending Uniswap fees are split between vault, CDP, and treasury.

```solidity
event FeeSplit(
    int24 tL,
    int24 tU,
    uint128 vaultA,
    uint128 vaultB,
    uint128 cdpA,
    uint128 cdpB,
    uint128 treasA,
    uint128 treasB
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `tL` | `int24` | No | Range lower tick where fees were collected |
| `tU` | `int24` | No | Range upper tick |
| `vaultA` | `uint128` | No | Volatile fees to vault depositors |
| `vaultB` | `uint128` | No | Stable fees to vault depositors |
| `cdpA` | `uint128` | No | Volatile fees to CDP suppliers |
| `cdpB` | `uint128` | No | Stable fees to CDP suppliers |
| `treasA` | `uint128` | No | Volatile fees to treasury |
| `treasB` | `uint128` | No | Stable fees to treasury |

**Backend use cases**:
- Track fee distribution
- Calculate per-stakeholder yields
- Revenue analytics

---

#### `RebalanceExecuted`

Emitted after a successful rebalance.

```solidity
event RebalanceExecuted(
    int24 newAnchor,
    uint256 balA,
    uint256 balB,
    uint256 supply,
    bool swapped
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `newAnchor` | `int24` | No | New anchor tick |
| `balA` | `uint256` | No | TokenA balance after rebalance |
| `balB` | `uint256` | No | TokenB balance after rebalance |
| `supply` | `uint256` | No | Total ALM supply |
| `swapped` | `bool` | No | Whether a token swap was performed |

**Backend use cases**:
- Track rebalance history
- Monitor ALM efficiency
- Detect rebalance patterns

---

#### `CdpFeesDrained`

Emitted when accrued CDP fees are transferred from ALM to CDP.

```solidity
event CdpFeesDrained(uint256 feeA, uint256 feeB);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `feeA` | `uint256` | No | Volatile fees drained |
| `feeB` | `uint256` | No | Stable fees drained |

---

#### `TreasuryFeesDrained`

Emitted when accrued protocol fees are sent to treasury.

```solidity
event TreasuryFeesDrained(
    address indexed dest,
    uint256 feeA,
    uint256 feeB
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `dest` | `address` | **Yes** | Treasury address |
| `feeA` | `uint256` | No | Volatile fees drained |
| `feeB` | `uint256` | No | Stable fees drained |

---

#### `EmergencyExit`

Emitted when all liquidity is emergency-withdrawn from Uniswap.

```solidity
event EmergencyExit(uint256 recoveredA, uint256 recoveredB);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `recoveredA` | `uint256` | No | Volatile tokens recovered |
| `recoveredB` | `uint256` | No | Stable tokens recovered |

**Backend use cases**:
- **Critical alert** — emergency action taken
- Track protocol state transitions

---

#### `BalanceSnapshot`

Emitted as diagnostic data during operations.

```solidity
event BalanceSnapshot(
    int24 tick,
    uint256 idleA,
    uint256 idleB,
    uint256 supply
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `tick` | `int24` | No | Current tick |
| `idleA` | `uint256` | No | Undeployed volatile balance |
| `idleB` | `uint256` | No | Undeployed stable balance |
| `supply` | `uint256` | No | Total ALM supply |

---

### AzothConfig Events

Events emitted by the config/registry contract.

---

#### `PoolRegistered`

Emitted when a new pool is registered.

```solidity
event PoolRegistered(
    bytes32 indexed poolId,
    address uniPool,
    address engine,
    address lending,
    address volatile,
    address stable
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `poolId` | `bytes32` | **Yes** | New pool identifier |
| `uniPool` | `address` | No | Uniswap V3 pool |
| `engine` | `address` | No | AzothALM address |
| `lending` | `address` | No | AzothCDP address |
| `volatile` | `address` | No | Volatile token |
| `stable` | `address` | No | Stable token |

**Backend use cases**:
- Auto-detect new pools
- Set up event listeners for new pool contracts
- Initialize pool data in database

---

#### `PoolStatusChanged`

Emitted when a pool is enabled or disabled.

```solidity
event PoolStatusChanged(bytes32 indexed poolId, bool live);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `poolId` | `bytes32` | **Yes** | Pool identifier |
| `live` | `bool` | No | New status |

---

#### `ParamUpdated`

Emitted when a global protocol parameter changes.

```solidity
event ParamUpdated(string indexed name, uint256 prev, uint256 next);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `name` | `string` | **Yes** | Parameter name (e.g., "cdpFeeShareBps") |
| `prev` | `uint256` | No | Previous value |
| `next` | `uint256` | No | New value |

**Backend use cases**:
- Track governance changes
- Audit trail for parameter updates
- Recalculate affected metrics

---

#### `KeeperSet`

Emitted when a keeper is added or removed.

```solidity
event KeeperSet(address indexed keeper, bool active);
```

---

#### `SwapRouterSet`

Emitted when a swap router is whitelisted or removed.

```solidity
event SwapRouterSet(address indexed router, bool active);
```

---

### AzothVault Events

Events emitted by each pool's vault contract.

---

#### `VaultDeposit`

Emitted when the vault processes a deposit (called by Hub).

```solidity
event VaultDeposit(
    address indexed user,
    uint256 volatileIn,
    uint256 stableBorrowed,
    uint256 almMinted,
    uint256 sharesMinted
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | End user |
| `volatileIn` | `uint256` | No | Volatile deposited |
| `stableBorrowed` | `uint256` | No | Stable borrowed |
| `almMinted` | `uint256` | No | ALM minted |
| `sharesMinted` | `uint256` | No | Vault shares issued |

---

#### `VaultWithdraw`

Emitted when the vault processes a withdrawal (called by Hub).

```solidity
event VaultWithdraw(
    address indexed user,
    uint256 sharesBurned,
    uint256 almUnlocked,
    uint256 debtRepaid,
    uint256 volatileOut
);
```

| Parameter | Type | Indexed | Description |
|-----------|------|---------|-------------|
| `user` | `address` | **Yes** | End user |
| `sharesBurned` | `uint256` | No | Shares burned |
| `almUnlocked` | `uint256` | No | ALM collateral released |
| `debtRepaid` | `uint256` | No | Debt repaid |
| `volatileOut` | `uint256` | No | Volatile returned to user |

---

## Read Functions Reference

### AzothConfig (Registry)

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `getPool` | `getPool(bytes32 pid)` | `PoolEntry memory` | Full pool config |
| `getPoolCount` | `getPoolCount()` | `uint256` | Total registered pools |
| `getPoolIdAt` | `getPoolIdAt(uint256 index)` | `bytes32` | Pool ID at index |
| `getAllPoolIds` | `getAllPoolIds()` | `bytes32[] memory` | All pool IDs |
| `isPoolLive` | `isPoolLive(bytes32 pid)` | `bool` | Pool active status |
| `keeper` | `keeper(address)` | `bool` | Is address a keeper |
| `swapRouter` | `swapRouter(address)` | `bool` | Is address a whitelisted router |
| `engineToPool` | `engineToPool(address)` | `bytes32` | Reverse lookup: engine → pool |
| `lendingToPool` | `lendingToPool(address)` | `bytes32` | Reverse lookup: lending → pool |
| `cdpFeeShareBps` | `cdpFeeShareBps()` | `uint16` | CDP fee share (bps) |
| `protocolFeeShareBps` | `protocolFeeShareBps()` | `uint16` | Protocol fee share (bps) |
| `liquidationThresholdBps` | `liquidationThresholdBps()` | `uint24` | Liquidation threshold (bps) |
| `liquidationBonusBps` | `liquidationBonusBps()` | `uint16` | Liquidator bonus (bps) |
| `maxLiquidationCloseBps` | `maxLiquidationCloseBps()` | `uint16` | Max close factor (bps) |
| `rebalanceCooldownSeconds` | `rebalanceCooldownSeconds()` | `uint32` | Rebalance cooldown (seconds) |
| `twapWindowSeconds` | `twapWindowSeconds()` | `uint32` | TWAP window (seconds) |
| `maxTwapDeviationTicks` | `maxTwapDeviationTicks()` | `int24` | Max spot-TWAP deviation |
| `minTickMovement` | `minTickMovement()` | `int24` | Min tick change for rebalance |
| `maxSwapSlippageBps` | `maxSwapSlippageBps()` | `uint24` | Max rebalance swap slippage |
| `maxUtilizationBps` | `maxUtilizationBps()` | `uint24` | Max CDP utilization |
| `treasury` | `treasury()` | `address` | Treasury address |
| `hub` | `hub()` | `address` | Hub address |

---

### AzothLens (Aggregator)

The single entry point for aggregated reads. All functions are `view`.

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `protocolSnapshot` | `protocolSnapshot()` | `ProtocolSnapshot memory` | Protocol-wide TVL, supply, borrow, fees, positions |
| `globalConfig` | `globalConfig()` | `ConfigSnapshot memory` | All protocol parameters |
| `almSnapshot` | `almSnapshot(bytes32 poolId)` | `ALMSnapshot memory` | Full ALM state (holdings, ranges, fees, rebalance) |
| `cdpSnapshot` | `cdpSnapshot(bytes32 poolId)` | `CDPSnapshot memory` | Full CDP state (supply, borrow, fees, collateral) |
| `vaultSnapshot` | `vaultSnapshot(bytes32 poolId)` | `VaultSnapshot memory` | Vault state (shares, collateral, debt) |
| `userBalances` | `userBalances(address user, bytes32 poolId)` | `UserBalances memory` | All share balances + USD values |
| `cdpDebtView` | `cdpDebtView(bytes32 poolId, address user)` | `DebtView memory` | Extended debt position with liquidation info |
| `poolCard` | `poolCard(bytes32 poolId)` | `PoolCard memory` | Rich pool summary (30+ fields) |
| `allPoolCards` | `allPoolCards()` | `PoolCard[] memory` | Cards for all pools |
| `userPortfolio` | `userPortfolio(address user)` | `PortfolioEntry[] memory` | All positions with PnL |
| `userPortfolioEntry` | `userPortfolioEntry(address user, bytes32 poolId)` | `PortfolioEntry memory` | Single position details |
| `supplierPositions` | `supplierPositions(address user)` | `SupplierView[] memory` | CDP supplier positions |
| `hubStakeDetails` | `hubStakeDetails(address user, bytes32 poolId)` | `StakeView memory` | Enriched stake view |
| `hubAllStakes` | `hubAllStakes(address user)` | `StakeView[] memory` | All user stakes |
| `hubPreviewOpen` | `hubPreviewOpen(bytes32 poolId, uint256 volatileAmount)` | `OpenPreview memory` | Simulate position open |
| `hubPreviewClose` | `hubPreviewClose(address user, bytes32 poolId)` | `ClosePreview memory` | Simulate position close |
| `volatilePrice` | `volatilePrice(bytes32 poolId)` | `uint256` | Chainlink USD price (WAD) |
| `stablePrice` | `stablePrice(bytes32 poolId)` | `uint256` | Chainlink USD price (WAD) |
| `spotTick` | `spotTick(bytes32 poolId)` | `int24` | Current Uniswap spot tick |
| `twapTick` | `twapTick(bytes32 poolId)` | `int24` | TWAP tick |

---

### HubViewer

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `allStakes` | `allStakes(address user)` | `StakeView[] memory` | All user positions with full details |
| `stakeDetails` | `stakeDetails(address user, bytes32 poolId)` | `StakeView memory` | Single position details |
| `hasPosition` | `hasPosition(address user, bytes32 poolId)` | `bool` | Whether user has open position |
| `previewOpen` | `previewOpen(bytes32 poolId, uint256 volatileAmount)` | `OpenPreview memory` | Simulate open |
| `previewClose` | `previewClose(address user, bytes32 poolId)` | `ClosePreview memory` | Simulate close |
| `poolVolatileDeposited` | `poolVolatileDeposited(bytes32 poolId)` | `uint256` | Total volatile in pool |
| `poolActiveUsers` | `poolActiveUsers(bytes32 poolId)` | `uint256` | Active position count |

---

### LendingViewer

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `sharePrice` | `sharePrice()` | `uint256` | CDP share price (stable units) |
| `poolTotalAssets` | `poolTotalAssets()` | `uint256` | Total assets backing vault |
| `availableToBorrow` | `availableToBorrow()` | `uint256` | Available stable for borrowing |
| `utilizationBps` | `utilizationBps()` | `uint256` | Pool utilization (bps) |
| `totalSupplied` | `totalSupplied()` | `uint256` | Total stable deposited |
| `totalBorrowed` | `totalBorrowed()` | `uint256` | Total stable lent out |
| `totalCollateral` | `totalCollateral()` | `uint256` | Total ALM locked |
| `totalCollateralValueUSD` | `totalCollateralValueUSD()` | `uint256` | Collateral USD value (WAD) |
| `cumulativeFeesEarned` | `cumulativeFeesEarned()` | `uint256` | Cumulative stable fees |
| `unharvestableFees` | `unharvestableFees()` | `(uint256 valueA, uint256 valueB, uint256 valueUSD)` | Pending unharvested fees |
| `activeDebtCount` | `activeDebtCount()` | `uint256` | Number of active debt positions |
| `previewRedeem` | `previewRedeem(uint256 shares)` | `uint256 usdc` | Stable for given shares |
| `previewSupply` | `previewSupply(uint256 usdc)` | `uint256 shares` | Shares for given stable |
| `debtPosition` | `debtPosition(address user)` | `(uint256 collateralALM, uint256 collateralValueUSD, uint256 owedStable, uint256 owedValueUSD, uint256 collateralRatioBps, uint256 healthFactor, bool liquidatable)` | Full debt position |
| `liquidationTriggerPrice` | `liquidationTriggerPrice(address user)` | `uint256 priceUSD` | Liquidation trigger price (WAD) |
| `maxRepayableForLiquidation` | `maxRepayableForLiquidation(address user)` | `uint256` | Max repay in liquidation |
| `borrowerEquityUSD` | `borrowerEquityUSD(address user)` | `uint256` | Net equity USD (WAD) |
| `borrowerEquityInVolatile` | `borrowerEquityInVolatile(address user)` | `uint256` | Net equity in volatile tokens |

---

### EngineViewer

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `totalHoldings` | `totalHoldings(bool roundUp)` | `(uint256 totalA, uint256 totalB)` | Combined holdings |
| `idleBalanceA` | `idleBalanceA()` | `uint256` | Undeployed volatile |
| `idleBalanceB` | `idleBalanceB()` | `uint256` | Undeployed stable |
| `rangeHoldings` | `rangeHoldings(int24 lower, int24 upper, bool roundUp)` | `(uint256, uint256)` | Tokens in specific range |
| `activeRanges` | `activeRanges()` | `(int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU)` | Current tick boundaries |
| `rangeLiquidities` | `rangeLiquidities()` | `(uint128 wideLiq, uint128 baseLiq, uint128 limitLiq)` | Liquidity per range |
| `currentTick` | `currentTick()` | `int24` | Current Uniswap tick |
| `currentSqrtPrice` | `currentSqrtPrice()` | `uint160` | Current sqrtPriceX96 |
| `tokenPriceUSD` | `tokenPriceUSD()` | `uint256` | ALM price in USD (WAD) |
| `tokenPriceInA` | `tokenPriceInA()` | `uint256` | ALM price in tokenA (WAD) |
| `tokenPriceInB` | `tokenPriceInB()` | `uint256` | ALM price in tokenB (WAD) |
| `totalValueUSD` | `totalValueUSD()` | `uint256` | Total vault value USD (WAD) |
| `totalMinted` | `totalMinted()` | `uint256` | Total ALM supply |
| `grossPendingFees` | `grossPendingFees()` | `(uint128 feeA, uint128 feeB)` | Total uncollected fees |
| `cdpPendingFees` | `cdpPendingFees()` | `(uint128 feeA, uint128 feeB)` | CDP share of pending fees |
| `treasuryPendingFees` | `treasuryPendingFees()` | `(uint128 feeA, uint128 feeB)` | Treasury share of pending fees |
| `vaultPendingFees` | `vaultPendingFees()` | `(uint128 feeA, uint128 feeB)` | Vault share of pending fees |
| `cdpOwedFees` | `cdpOwedFees()` | `(uint128 owedA, uint128 owedB)` | Collected fees owed to CDP |
| `treasuryOwedFees` | `treasuryOwedFees()` | `(uint128 owedA, uint128 owedB)` | Collected fees owed to treasury |
| `anchorTick` | `anchorTick()` | `int24` | Last rebalance anchor tick |
| `lastRebalanceTimestamp` | `lastRebalanceTimestamp()` | `uint48` | Last rebalance time |
| `cooldownRemaining` | `cooldownRemaining()` | `uint256` | Seconds until next rebalance |
| `isRebalanceReady` | `isRebalanceReady()` | `(bool ready, string memory reason)` | Rebalance readiness check |
| `twapTick` | `twapTick()` | `int24` | TWAP tick |
| `previewDeposit` | `previewDeposit(uint256 maxA, uint256 maxB)` | `(uint256 willMint, uint256 willUseA, uint256 willUseB)` | Simulate deposit |
| `previewWithdraw` | `previewWithdraw(uint256 burnAmount)` | `(uint256 willGetA, uint256 willGetB)` | Simulate withdrawal |
| `depositRatio` | `depositRatio()` | `uint256 bPerA` | TokenB per tokenA ratio (WAD) |

---

### AzothHub

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `stakes` | `stakes(address user, bytes32 poolId)` | `(uint256 depositedVolatile, uint256 vaultShares, uint48 openedAt)` | Raw stake data |
| `poolTotalDepositsVolatile` | `poolTotalDepositsVolatile(bytes32 poolId)` | `uint256` | Total volatile in pool |
| `poolUserCount` | `poolUserCount(bytes32 poolId)` | `uint256` | Active user count |

---

### AzothCDP

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `totalAssets` | `totalAssets()` | `uint256` | Total assets including uncollected V3 fees (ERC-4626) |
| `poolDeposits` | `poolDeposits()` | `uint256` | Total stable deposited |
| `poolBorrowed` | `poolBorrowed()` | `uint256` | Total stable lent out |
| `poolAvailable` | `poolAvailable()` | `uint256` | Available for borrowing |
| `earnedFeesStable` | `earnedFeesStable()` | `uint256` | Cumulative stable fees |
| `earnedFeesVolatile` | `earnedFeesVolatile()` | `uint256` | Cumulative volatile fees |
| `totalCollateralALM` | `totalCollateralALM()` | `uint256` | Total locked ALM |
| `totalOwedStable` | `totalOwedStable()` | `uint256` | Total outstanding debt |

---

### AzothVault

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `totalAssets` | `totalAssets()` | `uint256` | Net vault assets (volatile units) |
| `sharePrice` | `sharePrice()` | `uint256` | Share price (WAD) |
| `previewDeposit` | `previewDeposit(uint256 volatileAmount)` | `uint256 shares` | Expected shares |
| `previewWithdraw` | `previewWithdraw(uint256 shares)` | `uint256 volatileOut` | Expected volatile out |
| `totalCollateralALM` | `totalCollateralALM()` | `uint256` | Total ALM collateral |
| `totalDebtStable` | `totalDebtStable()` | `uint256` | Total stable debt |
| `healthFactor` | `healthFactor()` | `uint256` | Vault health factor (WAD) |
| `poolId` | `poolId()` | `bytes32` | Associated pool ID |

---

### AzothALM

| Function | Signature | Returns | Description |
|----------|-----------|---------|-------------|
| `totalHoldings` | `totalHoldings()` | `(uint256 totalA, uint256 totalB)` | Total holdings |
| `totalHoldingsWithFees` | `totalHoldingsWithFees()` | `(uint256 totalA, uint256 totalB)` | Holdings + pending fees |
| `wLower` | `wLower()` | `int24` | Wide lower tick |
| `wUpper` | `wUpper()` | `int24` | Wide upper tick |
| `bLower` | `bLower()` | `int24` | Base lower tick |
| `bUpper` | `bUpper()` | `int24` | Base upper tick |
| `lLower` | `lLower()` | `int24` | Limit lower tick |
| `lUpper` | `lUpper()` | `int24` | Limit upper tick |
| `anchorTick` | `anchorTick()` | `int24` | Anchor tick |
| `lastRebalanceAt` | `lastRebalanceAt()` | `uint48` | Last rebalance timestamp |
| `treasuryOwedA` | `treasuryOwedA()` | `uint128` | Treasury owed tokenA |
| `treasuryOwedB` | `treasuryOwedB()` | `uint128` | Treasury owed tokenB |
| `cdpOwedA` | `cdpOwedA()` | `uint128` | CDP owed tokenA |
| `cdpOwedB` | `cdpOwedB()` | `uint128` | CDP owed tokenB |
| `cdpPendingFeesInStable` | `cdpPendingFeesInStable()` | `uint256` | CDP's uncollected V3 fees in stable units |
| `readSlots` | `readSlots(bytes32[] calldata slots)` | `bytes32[] memory` | Raw storage reads |

---

## Indexing Strategy

### Event Priority Tiers

**Tier 1 — Must index** (user-facing state changes):
| Event | Contract | Why |
|-------|----------|-----|
| `PositionOpened` | Hub | New position tracking |
| `PositionClosed` | Hub | Position closure |
| `PositionReduced` | Hub | Partial exits |
| `CollateralBoosted` | Hub | Collateral changes |
| `DebtReduced` | Hub | Debt changes |
| `LiquidationTriggered` | Hub | Liquidation tracking |
| `StableSupplied` | CDP | Supply tracking |
| `StableRedeemed` | CDP | Withdrawal tracking |
| `BadDebt` | CDP | Protocol solvency alerts |

**Tier 2 — Should index** (protocol operations):
| Event | Contract | Why |
|-------|----------|-----|
| `RebalanceExecuted` | ALM | Rebalance history |
| `RangesUpdated` | ALM | Range analytics |
| `FeeSplit` | ALM | Revenue tracking |
| `FeesHarvested` | CDP | Fee distribution |
| `PoolRegistered` | Config | New pool detection |
| `PoolStatusChanged` | Config | Pool status |
| `ParamUpdated` | Config | Governance audit trail |

**Tier 3 — Nice to have** (deep analytics):
| Event | Contract | Why |
|-------|----------|-----|
| `LiquidityAdded` | ALM | LP flow tracking |
| `LiquidityRemoved` | ALM | LP flow tracking |
| `VaultDeposit` | Vault | Internal flow tracking |
| `VaultWithdraw` | Vault | Internal flow tracking |
| `CdpFeesDrained` | ALM | Fee flow |
| `TreasuryFeesDrained` | ALM | Fee flow |
| `BalanceSnapshot` | ALM | Diagnostics |
| `EmergencyExit` | ALM | Critical alert |

### Recommended Indexer Architecture

```
                   ┌─────────────────────┐
                   │  Arbitrum RPC Node   │
                   └──────────┬──────────┘
                              │
                    ┌─────────▼─────────┐
                    │  Event Listener /  │
                    │  Subgraph Indexer   │
                    └─────────┬─────────┘
                              │
              ┌───────────────┼───────────────┐
              ▼               ▼               ▼
        ┌──────────┐   ┌──────────┐   ┌──────────┐
        │ Positions│   │ Lending  │   │ Protocol │
        │  Table   │   │  Table   │   │  Stats   │
        └──────────┘   └──────────┘   └──────────┘
```

### Polling for State (Complement to Events)

Some data must be polled rather than derived from events alone:

| Data | Function | Frequency | Purpose |
|------|----------|-----------|---------|
| Health factors | `lendingViewer.debtPosition(user)` | Every block or 12s | Liquidation detection |
| ALM prices | `engineViewer.tokenPriceUSD()` | Every 30s | Price feeds |
| Utilization | `lendingViewer.utilizationBps()` | Every 60s | Capacity monitoring |
| Rebalance readiness | `engineViewer.isRebalanceReady()` | Every 60s | Keeper triggering |
| Protocol TVL | `lens.protocolSnapshot()` | Every 5 min | Dashboard metrics |
| Pool cards | `lens.allPoolCards()` | Every 5 min | Pool listings |

---

## Health Monitoring & Liquidation Detection

### Detecting Liquidatable Positions

**Step 1**: Get all active positions. Use `PositionOpened` / `PositionClosed` events to maintain a list of active users per pool.

**Step 2**: For each active user, poll health:

```solidity
// Per-pool LendingViewer
(
    uint256 collateralALM,
    uint256 collateralValueUSD,
    uint256 owedStable,
    uint256 owedValueUSD,
    uint256 collateralRatioBps,
    uint256 healthFactor,
    bool liquidatable
) = lendingViewer.debtPosition(userAddress);

if (liquidatable) {
    uint256 maxRepay = lendingViewer.maxRepayableForLiquidation(userAddress);
    // Queue for liquidation
}
```

**Step 3**: Calculate profit:
```
liquidatorBonus = liquidationBonusBps / 10000 // e.g., 5%
almSeized = repayAmount * (1 + liquidatorBonus) / almPriceInStable
profit = almSeized * almPriceUSD - repayAmount * stablePriceUSD
```

### Key Thresholds

| Parameter | Default | Description |
|-----------|---------|-------------|
| `liquidationThresholdBps` | 10300 | Position is liquidatable when CR < 103% |
| `liquidationBonusBps` | 500 | Liquidator receives 5% bonus on seized collateral |
| `maxLiquidationCloseBps` | 5000 | Max 50% of debt can be liquidated at once |

### Liquidation Trigger Price

```solidity
// Get the volatile token price at which a position becomes liquidatable
uint256 triggerPrice = lendingViewer.liquidationTriggerPrice(userAddress);
// triggerPrice is in WAD (18 decimals), USD
```

This is useful for setting up price-based alerts.

---

## Fee Tracking

### Fee Flow

```
Uniswap V3 Trading Fees
         │
         ▼
    ┌─────────┐
    │ AzothALM │ ← Collects fees during rebalance
    └────┬────┘
         │
    ┌────┴───────────────────────────┐
    │         Fee Split              │
    │  (FeeSplit event per range)    │
    ├────────────┬───────────────────┤
    ▼            ▼                   ▼
 Vault       CDP Suppliers       Treasury
(remainder)  (cdpFeeShareBps)  (protocolFeeShareBps)
```

### Tracking Fee Revenue

1. **Real-time pending fees** (uncollected from Uniswap):
   ```solidity
   (uint128 feeA, uint128 feeB) = engineViewer.grossPendingFees();
   (uint128 cdpA, uint128 cdpB) = engineViewer.cdpPendingFees();
   (uint128 treasA, uint128 treasB) = engineViewer.treasuryPendingFees();
   (uint128 vaultA, uint128 vaultB) = engineViewer.vaultPendingFees();
   ```

2. **Collected but undrained fees** (in ALM, awaiting drain):
   ```solidity
   (uint128 owedA, uint128 owedB) = engineViewer.cdpOwedFees();
   (uint128 towedA, uint128 towedB) = engineViewer.treasuryOwedFees();
   ```

3. **Cumulative harvested fees** (already distributed):
   ```solidity
   uint256 stableFees = cdp.earnedFeesStable();
   uint256 volatileFees = cdp.earnedFeesVolatile();
   ```

4. **CDP's total uncollected fee value** (included in `totalAssets` automatically):
   ```solidity
   uint256 pendingStableValue = alm.cdpPendingFeesInStable(); // uncollected V3 fees in stable terms
   uint128 owedB = alm.cdpOwedB();                            // collected but not yet harvested
   // Both are already included in cdp.totalAssets() and reflected in share price
   ```

> **Note**: `cdp.totalAssets()` = poolAvailable + poolBorrowed + earnedFeesStable + cdpOwedB + cdpPendingFeesInStable. The share price reflects all fee layers in real-time.

### APY Calculation

**Supply APY** (for CDP lenders):
```
APY = (currentSharePrice / previousSharePrice - 1) * (365 days / timePeriod) * 10000
// Result in bps
```

Track `sharePrice()` from `LendingViewer` at regular intervals (e.g., daily) and compute the annualized return.

**LP APY** (for leveraged positions):
```
APY = feeRevenuePerYear / totalValueLocked * 10000
// Track via FeeSplit events or totalValueUSD changes over time
```

---

## Number Formats & Conversions

### Summary Table

| Data Type | Decimal Places | Format Name | Example Raw | Example Formatted |
|-----------|----------------|-------------|-------------|-------------------|
| WETH amounts | 18 | Native | `1000000000000000000` | `1.0 WETH` |
| USDC amounts | 6 | Native | `1000000` | `1.0 USDC` |
| ALM amounts | 18 | Native | `5000000000000000000` | `5.0 ALM` |
| USD prices | 18 | WAD | `3500000000000000000000` | `$3,500.00` |
| Health factor | 18 | WAD | `1450000000000000000` | `1.45` |
| Share price (vault) | 18 | WAD | `1020000000000000000` | `1.02` |
| Share price (CDP) | stable decimals | Native | `1020000` (6 dec) | `1.02 USDC` |
| Collateral ratio | 0 | BPS | `15000` | `150%` |
| Utilization | 0 | BPS | `6000` | `60%` |
| Fee share | 0 | BPS | `1000` | `10%` |
| PnL percent | 0 | BPS (signed) | `-350` | `-3.5%` |
| Uniswap tick | 0 | Raw | `-198432` | Price via `1.0001^tick` |
| Timestamp | 0 | Unix | `1712188800` | `2024-04-04 00:00:00` |

### Conversion Formulas

**WAD to float**: `value / 1e18`

**BPS to percentage**: `value / 100`

**Token amount to float**: `value / 10^decimals`

**Tick to price**: `price = 1.0001^tick * 10^(decimalsA - decimalsB)`

**sqrtPriceX96 to price**: `price = (sqrtPriceX96 / 2^96)^2 * 10^(decimalsA - decimalsB)`

---

## Subgraph / Indexer Schema Suggestions

### Entities

```graphql
type Pool @entity {
  id: Bytes!                    # poolId (bytes32)
  volatile: Bytes!              # volatile token address
  stable: Bytes!                # stable token address
  volatileSymbol: String!
  stableSymbol: String!
  engine: Bytes!
  lending: Bytes!
  vault: Bytes!
  live: Boolean!
  totalValueLockedUSD: BigDecimal!
  totalDepositsVolatile: BigDecimal!
  totalSupplied: BigDecimal!
  totalBorrowed: BigDecimal!
  utilizationBps: Int!
  activeUsers: Int!
  cumulativeFeesUSD: BigDecimal!
  createdAt: BigInt!
  createdTx: Bytes!
}

type Position @entity {
  id: ID!                       # {user}-{poolId}
  user: Bytes!
  pool: Pool!
  depositedVolatile: BigDecimal!
  vaultShares: BigDecimal!
  openedAt: BigInt!
  openTx: Bytes!
  closedAt: BigInt
  closeTx: Bytes
  status: PositionStatus!       # OPEN, CLOSED, LIQUIDATED
  totalTopUps: BigDecimal!
  totalPaydowns: BigDecimal!
}

enum PositionStatus {
  OPEN
  CLOSED
  LIQUIDATED
}

type PositionAction @entity {
  id: ID!                       # {txHash}-{logIndex}
  position: Position!
  action: ActionType!
  timestamp: BigInt!
  txHash: Bytes!
  volatileAmount: BigDecimal
  stableAmount: BigDecimal
  almAmount: BigDecimal
  sharesAmount: BigDecimal
}

enum ActionType {
  OPEN
  CLOSE
  REDUCE
  TOP_UP
  PAY_DOWN
  LIQUIDATION
}

type SupplyEvent @entity {
  id: ID!                       # {txHash}-{logIndex}
  pool: Pool!
  supplier: Bytes!
  amount: BigDecimal!
  shares: BigDecimal!
  isDeposit: Boolean!           # true=supply, false=redeem
  timestamp: BigInt!
  txHash: Bytes!
}

type Liquidation @entity {
  id: ID!                       # {txHash}-{logIndex}
  position: Position!
  liquidator: Bytes!
  repaid: BigDecimal!
  almSeized: BigDecimal!
  timestamp: BigInt!
  txHash: Bytes!
  hasBadDebt: Boolean!
}

type Rebalance @entity {
  id: ID!                       # {txHash}-{logIndex}
  pool: Pool!
  newAnchorTick: Int!
  wideRange: [Int!]!            # [lower, upper]
  baseRange: [Int!]!
  limitRange: [Int!]!
  swapped: Boolean!
  timestamp: BigInt!
  txHash: Bytes!
}

type FeeCollection @entity {
  id: ID!                       # {txHash}-{logIndex}
  pool: Pool!
  vaultFeeA: BigDecimal!
  vaultFeeB: BigDecimal!
  cdpFeeA: BigDecimal!
  cdpFeeB: BigDecimal!
  treasuryFeeA: BigDecimal!
  treasuryFeeB: BigDecimal!
  timestamp: BigInt!
}

type ProtocolStat @entity {
  id: ID!                       # "current" or date string
  totalValueLockedUSD: BigDecimal!
  totalSupplied: BigDecimal!
  totalBorrowed: BigDecimal!
  totalFeesUSD: BigDecimal!
  activePools: Int!
  activePositions: Int!
  timestamp: BigInt!
}

type ParamChange @entity {
  id: ID!                       # {txHash}-{logIndex}
  name: String!
  previousValue: BigInt!
  newValue: BigInt!
  timestamp: BigInt!
  txHash: Bytes!
}
```

### Key Queries to Support

1. **User positions**: All open/closed positions for a user with PnL
2. **Pool overview**: TVL, utilization, APY, active users per pool
3. **Liquidation history**: Recent liquidations with profitability
4. **Fee revenue**: Time-series fee data per pool
5. **Rebalance history**: Frequency, range changes, swap activity
6. **Supply/withdraw history**: Lender activity per pool
7. **Protocol TVL time-series**: Daily/hourly TVL snapshots
8. **Parameter change log**: Governance audit trail
