# Azoth Protocol -- Technical Documentation

> Leveraged Liquidity Provision on Uniswap V3 via Automated Liquidity Management (ALM)

---

## Table of Contents

1. [Protocol Overview](#1-protocol-overview)
2. [Architecture & Contract Map](#2-architecture--contract-map)
3. [User Lifecycle: Open, Manage, Close](#3-user-lifecycle-open-manage-close)
4. [Automated Liquidity Manager (ALM)](#4-automated-liquidity-manager-alm)
5. [Rebalancing Engine](#5-rebalancing-engine)
6. [CDP (Collateralized Debt Position) Lending](#6-cdp-collateralized-debt-position-lending)
7. [Leverage Mechanics](#7-leverage-mechanics)
8. [Fee Architecture](#8-fee-architecture)
9. [Oracle Integration](#9-oracle-integration)
10. [Liquidation System](#10-liquidation-system)
11. [Health Factor Mathematics](#11-health-factor-mathematics)
12. [Token Mechanics](#12-token-mechanics)
13. [Security Model](#13-security-model)
14. [Protocol Parameters](#14-protocol-parameters)
15. [Deployment Addresses (Arbitrum)](#15-deployment-addresses-arbitrum)
16. [Full Mathematical Reference](#16-full-mathematical-reference)

---

## 1. Protocol Overview

Azoth is a leveraged liquidity provision protocol on Arbitrum. Users deposit a volatile asset (WETH), and the protocol automatically:

1. Borrows a matching amount of stablecoins (USDC) from an internal lending pool
2. Deploys both tokens as concentrated liquidity into a Uniswap V3 pool
3. Actively manages three concurrent tick ranges to maximize fee capture
4. Continuously rebalances positions as price moves

The result is ~2x leveraged LP exposure: users put up only the volatile side, the protocol supplies the stable side via its CDP, and Uniswap V3 trading fees accrue to the position. The protocol earns by splitting a portion of those trading fees to CDP depositors and the treasury.

### Who Participates

| Role | What They Do |
|------|-------------|
| **LP Depositor** | Deposits WETH via Hub. Gets leveraged LP exposure + fee yield. |
| **CDP Supplier** | Deposits USDC into AzothCDP (ERC4626). Earns interest from borrower fees + share of Uniswap trading fees. |
| **Keeper** | Off-chain bot that triggers rebalances and fee harvests. |
| **Liquidator** | Repays debt of underwater positions, seizes collateral at a discount. |
| **Guardian/Treasury** | Admin: pauses contracts, upgrades proxies, sets parameters. |

---

## 2. Architecture & Contract Map

### Core Contracts (UUPS Proxies)

```
                                 +──────────────+
                    User ───────>│  AzothHub    │  Entry point for all user operations
                                 +──────┬───────+
                                        │
                         depositFor / withdrawFor / liquidateFor
                                        │
                                 +──────▼───────+
                                 │ AzothVault   │  Position manager (ERC4626 over volatile)
                                 +──┬───────┬───+
                    addLiquidity /  │       │  openDebt / lockCollateral /
                    removeLiquidity │       │  settleDebt / unlockCollateral
                                   │       │
                          +────────▼──+  +─▼─────────+
                          │ AzothALM  │  │ AzothCDP   │
                          │ (ERC20)   │  │ (ERC4626)  │
                          +─────┬─────+  +────────────+
                                │              ▲
                          mint/burn            │ deposit USDC
                          liquidity            │ (CDP suppliers)
                                │              │
                          +─────▼─────+        │
                          │ Uniswap   │        │
                          │ V3 Pool   │   External Users
                          +-----------+
```

```
+──────────────+
│ AzothConfig  │  Central registry: pools, parameters, keepers, routers
+──────────────+
```

### Contract Responsibilities

| Contract | File | Role |
|----------|------|------|
| **AzothHub** | `src/core/hub/AzothHub.sol` | Single user-facing entry point. Delegates to Vault. |
| **HubActions** | `src/core/hub/libs/HubActions.sol` | Library: open, close, reduce, topUp, payDown, liquidate logic. |
| **AzothVault** | `src/core/vault/AzothVault.sol` | Manages aggregate position state. ERC4626 over volatile token. |
| **AzothVaultLib** | `src/core/vault/libs/AzothVaultLib.sol` | Library: deposit, withdraw, topUp, payDown, liquidate, health factor, borrow computation. |
| **AzothALM** | `src/core/engine/AzothALM.sol` | ERC20 LP token. Manages Uniswap V3 positions. Handles rebalance. |
| **AzothALMLib** | `src/core/engine/libs/AzothALMLib.sol` | Library: rebalance execution, range building, fee splitting, Uniswap V3 math. |
| **AzothCDP** | `src/core/lending/AzothCDP.sol` | ERC4626 stablecoin vault. Manages borrowing, collateral, liquidation. |
| **LendingCore** | `src/core/lending/libs/LendingCore.sol` | Library: openDebt, settleDebt, lockCollateral, unlockCollateral, boostCollateral, seize. |
| **LendingAccounting** | `src/core/lending/libs/LendingAccounting.sol` | Library: computeTotalAssets, computeHealthFactor. |
| **AzothConfig** | `src/core/registry/AzothConfig.sol` | Pool registry, global parameters, keeper/router whitelists. |
| **PriceFetcher** | `src/libraries/PriceFetcher.sol` | Chainlink oracle reader with staleness checks. |
| **TokenMath** | `src/libraries/TokenMath.sol` | Decimal normalization (WAD conversions). |

### Viewer Contracts (Non-Proxied, Redeployable)

| Contract | Purpose |
|----------|---------|
| **EngineViewer** | Query ALM range state, holdings, fees |
| **LendingViewer** | Query CDP debt positions, health factors |
| **HubViewer** | Query user stakes, position analytics |
| **AzothLens** | Aggregated protocol-wide views |

---

## 3. User Lifecycle: Open, Manage, Close

### 3.1 Opening a Position

**Call:** `Hub.open(poolId, volatileAmount, minShares)`

```
Step 1: Hub pulls WETH from user
Step 2: Hub transfers WETH to Vault
Step 3: Vault computes how much USDC to borrow (based on pool price + range geometry)
Step 4: Vault calls CDP.openDebt() --> borrows USDC
Step 5: Vault calls ALM.addLiquidity(WETH, USDC) --> mints ALM tokens
Step 6: Vault calls CDP.lockCollateral() --> locks ALM tokens as collateral
Step 7: Vault mints vault shares to user
Step 8: Hub records the stake: { depositedVolatile, vaultShares, openedAt }
```

**Borrow computation** (`AzothVaultLib._borrowFromPoolPrice`):
The stable amount to borrow is computed using the current Uniswap V3 pool price and the protocol's range geometry. It uses `AzothALMLib.stableForVolatile()`, which splits the volatile amount between base (90%) and wide (10%) ranges, then for each range derives the exact USDC needed via Uniswap V3 liquidity math:

```
stableNeeded = ratioB(baseA, sqrtPrice, center-baseHalf, center+baseHalf)
             + ratioB(wideA, sqrtPrice, center-wideHalf, center+wideHalf)
```

Where `ratioB` computes liquidity from the volatile amount, then derives the matching stable amount.

**TWAP Guard:** Before depositing, the vault checks that the current spot tick doesn't deviate more than `maxTwapDeviationTicks` from a 60-second TWAP. This prevents sandwich attacks on deposits.

**Seed Lock:** On first deposit, `seedLock` shares (1e12 for WETH's 18 decimals) are minted to `address(0xdead)` to prevent share inflation attacks.

### 3.2 Closing a Position (Full Withdrawal)

**Call:** `Hub.close(poolId, minVolatileOut)`

```
Step 1: Hub reads user's stake
Step 2: Hub calls Vault.withdrawFor(user, allShares, minVolatileOut)
Step 3: Vault computes proportional amounts:
          almToUnlock = totalCollateralALM * shares / totalSupply
          debtToRepay = totalDebtStable * shares / totalSupply
Step 4: Vault calls CDP.unlockCollateral(almToUnlock)
Step 5: Vault calls ALM.removeLiquidity(almToUnlock) --> gets (gotWETH, gotUSDC)
Step 6: If gotUSDC < debtToRepay:
          Vault swaps WETH -> USDC via Uniswap swap router (exactOutputSingle)
Step 7: Vault calls CDP.settleDebt(min(gotUSDC, debtToRepay))
Step 8: Vault burns user's vault shares
Step 9: Remaining WETH transferred back to user via Hub
Step 10: Hub deletes the stake record
```

**Swap-on-close:** When price has moved significantly, the ALM may return more WETH and less USDC than needed to repay debt. The vault uses Uniswap's `exactOutputSingle` to swap just enough WETH to cover the shortfall. If the swap fails (e.g., insufficient liquidity), the vault proceeds with what it has.

### 3.3 Partial Withdrawal (Reduce)

**Call:** `Hub.reduce(poolId, sharesToRemove, minVolatileOut)`

Same withdrawal logic as close, but:
- Cannot remove all shares (must leave a position)
- Updates stake proportionally: `depositedVolatile -= depositedVolatile * sharesToRemove / vaultShares`

### 3.4 Top Up (Add Collateral)

**Call:** `Hub.topUp(poolId, amountWETH, amountUSDC)`

```
Step 1: Hub pulls WETH and/or USDC from user, transfers to Vault
Step 2: Vault computes correct ratio based on pool price + range geometry
Step 3: Vault mints ALM via ALM.addLiquidity()
Step 4: Vault locks new ALM as additional collateral in CDP
Step 5: Vault returns excess tokens (ratio adjustment) to user via Hub
```

This improves the health factor without borrowing more.

### 3.5 Pay Down (Reduce Debt)

**Call:** `Hub.payDown(poolId, stableAmount)`

```
Step 1: Hub pulls USDC from user, transfers to Vault
Step 2: Vault calls CDP.settleDebt(stableAmount)
Step 3: Vault reduces totalDebtStable
```

This improves the health factor by reducing the borrowed amount.

---

## 4. Automated Liquidity Manager (ALM)

The ALM (`AzothALM`) is the protocol's core engine. It is an ERC20 token whose supply represents fractional ownership of all Uniswap V3 LP positions managed by the protocol.

### 4.1 Three Concurrent Ranges

The ALM maintains three Uniswap V3 positions simultaneously:

| Range | Half-Width (Ticks) | Weight | Purpose |
|-------|-------------------|--------|---------|
| **Wide** | 5,310 | 10% of volatile | Broad range for consistent fee collection across large price moves. Acts as a safety net -- still earns fees even during volatility. |
| **Base** | 2,630 | 90% of volatile | Concentrated around current price for maximum fee generation. This is where most capital sits. |
| **Limit** | 490 | Remainder tokens | Single-sided range above or below current price. Captures directional overflow and provides additional capital efficiency. |

**Invariant:** `wideRangeTicks > baseRangeTicks > limitRangeTicks`

### 4.2 Range Geometry

All ranges are **symmetric** around a "center" tick, which is the current tick rounded to the nearest tick-spacing boundary:

```
center = alignNearest(currentTick, tickSpacing)

Wide:  [center - 5310, center + 5310]
Base:  [center - 2630, center + 2630]
Limit: single-sided, direction based on price movement since last rebalance
```

**Limit range direction:**
- If price moved UP since anchor: use **ask** range (above current price) = `[ceil, ceil + 490]`
- If price moved DOWN since anchor: use **bid** range (below current price) = `[floor - 490, floor]`

Where `floor = alignDown(tick, spacing)` and `ceil = floor + spacing`.

This creates a "chase" behavior: the limit range is placed in the direction of recent momentum, capturing tokens flowing through the range and increasing capital efficiency.

### 4.3 ALM Token Pricing

The ALM token represents a pro-rata claim on all underlying assets:

```
ALM Price (USD) = (holdingsA * priceA + holdingsB * priceB) / totalSupply

Where:
  holdingsA = sum of WETH across all 3 ranges + idle WETH balance - reserved fees
  holdingsB = sum of USDC across all 3 ranges + idle USDC balance - reserved fees
```

For health factor calculations, `totalHoldingsWithFees()` is used, which also includes the vault's share of uncollected Uniswap V3 fees:

```
adjustedHoldingsA = holdingsA + grossPendingFeeA * vaultBps / 10000
adjustedHoldingsB = holdingsB + grossPendingFeeB * vaultBps / 10000
```

Where `vaultBps = 10000 - cdpFeeShareBps - protocolFeeShareBps`.

### 4.4 Adding Liquidity

When `addLiquidity(maxA, maxB, minA, minB, recipient)` is called:

1. **Passive Rebalance:** If ranges exist, drain all, collect fees, split fees, rebuild ranges at current tick
2. **First Deposit:** Price ALM at $1. `minted = valueInUSDC * 10^(18-6)`. Seed lock sent to dead address.
3. **Subsequent Deposits:**
   - If caller is the Vault: accept exact amounts (no ratio adjustment)
   - Otherwise: adjust to match the pool's value ratio
   - `minted = supply * depositValue / totalValue`
4. **Deploy:** Mint liquidity into all three ranges from idle balances

### 4.5 Removing Liquidity

When `removeLiquidity(burnAmount, minA, minB, recipient)` is called:

1. Compute proportional withdrawal from each range:
   - `burnLiq = rangeLiquidity * burnAmount / totalSupply`
2. Burn that liquidity from Uniswap, collect tokens + fees
3. Split collected fees (CDP/protocol/vault shares)
4. Return position tokens + vault's share of fees proportionally
5. Also return proportional share of idle balances
6. Burn the ALM tokens

---

## 5. Rebalancing Engine

### 5.1 When Does a Rebalance Happen?

Rebalances are triggered by keepers (whitelisted off-chain bots) and require three preconditions:

1. **Cooldown:** `block.timestamp >= lastRebalanceAt + rebalanceCooldownSeconds` (default: 1 hour)
2. **Minimum tick movement:** `|currentTick - anchorTick| >= minTickMovement` (default: 10 ticks)
3. **TWAP deviation check:** `|spotTick - twapTick| <= maxTwapDeviationTicks` (default: 500 ticks, window: 30 min)

### 5.2 Standard Rebalance Flow

**Call:** `ALM.executeRebalance()` (keeper-only)

```
Phase 1 -- DRAIN
  For each range (wide, base, limit):
    1. Read position liquidity from Uniswap pool.positions()
    2. Burn 100% of liquidity via pool.burn(lower, upper, liquidity)
    3. Collect all tokens + fees via pool.collect(max, max)
    4. Separate principal (burned amounts) from fees (collected - burned)

Phase 2 -- SPLIT FEES
  For collected fees (feesA, feesB):
    cdpOwedA  += feesA * cdpFeeShareBps / 10000    (default 10%)
    cdpOwedB  += feesB * cdpFeeShareBps / 10000
    treasuryOwedA += feesA * protocolFeeShareBps / 10000  (default 0%)
    treasuryOwedB += feesB * protocolFeeShareBps / 10000

  Remaining fees (90%) stay as idle balance, accruing to ALM holders.

Phase 3 -- BUILD NEW RANGES
  1. Read current tick from pool.slot0()
  2. Compute center = alignNearest(tick, spacing)
  3. Wide:  [center - 5310, center + 5310]
  4. Base:  [center - 2630, center + 2630]
  5. Limit: if tick >= anchorTick -> ask range (above)
           if tick <  anchorTick -> bid range (below)
  6. Update anchorTick = tick
  7. Update lastRebalanceAt = now

Phase 4 -- DEPLOY
  1. Read idle balances (total balance - reserved fees)
  2. Split volatile by weight: baseA = idle * 90%, wideA = idle * 10%
  3. For each range, compute exact USDC budget via _ratioB():
       Given baseA volatile, derive liquidity, then compute matching stable
  4. If total USDC needed > available, scale down proportionally
  5. Mint liquidity:
     a. Base range first (highest priority, gets 90% volatile)
     b. Wide range second (gets 10% volatile)
     c. Limit range last (gets remaining overflow tokens)
  6. Each mint: compute max liquidity from available tokens, call pool.mint()
```

### 5.3 Swap Rebalance

**Call:** `ALM.executeSwapRebalance(instruction)` (keeper-only)

Same as standard rebalance, but between Phase 2 (split fees) and Phase 3 (build ranges), the keeper can execute an arbitrary swap:

```
SwapInstruction {
  sellA: bool         // true = sell WETH for USDC, false = sell USDC for WETH
  sellAmount: uint256
  router: address     // must be whitelisted in AzothConfig
  routerPayload: bytes // arbitrary calldata for the router
  minReceived: uint256 // slippage protection
}
```

**Validation:**
- Router must be whitelisted in config (`config.swapRouter(router) == true`)
- Sold amount must not exceed `sellAmount`
- Received must be >= `minReceived`
- After the full rebalance + swap, TWAP deviation is re-checked

**Use case:** When price drifts significantly, the ALM may accumulate an imbalance (e.g., too much WETH, not enough USDC). The swap rebalance lets the keeper correct this before rebuilding ranges.

### 5.4 Passive Rebalance (On Deposit/Withdraw)

When users add or remove liquidity, the ALM performs a lightweight "passive rebalance":

```
1. If any ranges exist: drain all, collect fees, split fees
2. Rebuild ranges at current tick
3. (Ranges are rebuilt but liquidity is not re-deployed until after the deposit/withdrawal)
```

This ensures the ALM is always working with fresh range boundaries when capital enters or exits.

---

## 6. CDP (Collateralized Debt Position) Lending

The CDP (`AzothCDP`) is an ERC4626 vault that accepts USDC deposits from suppliers and lends those USDC to the Vault for leveraged LP.

### 6.1 Supplier Side (ERC4626)

**Deposit:** Users deposit USDC, receive azUSD shares (CDP vault shares).

```
totalAssets = poolAvailable + poolBorrowed + earnedFeesStable
            + engine.cdpOwedB()                    // harvested but unsent CDP fees
            + engine.cdpPendingFeesInStable()       // uncollected V3 fees (oracle-valued)
```

**Withdraw:** On withdrawal:
1. Internal fee harvest is triggered (`_harvestFeesInternal`)
2. Stables are drawn from `poolAvailable` first, then `earnedFeesStable`
3. Proportional share of `earnedFeesVolatile` (WETH fees) is also sent to withdrawer
4. Share price reflects all accrued fees, making CDP deposits yield-bearing

### 6.2 Borrower Side

All borrower operations are gated to `onlyHubOrVault`.

#### openDebt(user, stableAmount)
```
Checks:
  - poolAvailable >= stableAmount
  - (poolBorrowed + stableAmount) * 10000 / poolDeposits <= maxUtilizationBps (100%)
Effects:
  - poolBorrowed += stableAmount
  - poolAvailable -= stableAmount
  - debts[user].owedStable += stableAmount
  - Transfer USDC to caller (Vault)
```

#### lockCollateral(user, almAmount)
```
Effects:
  - Transfer ALM from caller to CDP
  - debts[user].collateralALM += almAmount
  - Verify healthFactor >= 1e18 after lock (if user has debt)
```

#### settleDebt(user, stableAmount)
```
Effects:
  - Cap stableAmount to debts[user].owedStable
  - Transfer USDC from caller to CDP
  - poolBorrowed -= stableAmount
  - poolAvailable += stableAmount
  - debts[user].owedStable -= stableAmount
```

#### unlockCollateral(user, almAmount)
```
Auth Check:
  - If user has debt AND caller is NOT Hub/Vault:
    - If remaining collateral == 0: revert (must settle debt first)
    - Else: verify healthFactor >= 1e18 after unlock
  - Hub/Vault can always unlock (they handle the full flow)
Effects:
  - debts[user].collateralALM -= almAmount
  - Transfer ALM to caller
```

#### boostCollateral(user, amtA, amtB)
```
Effects:
  - Pull WETH and/or USDC from caller
  - Call ALM.addLiquidity() --> mint ALM tokens
  - Lock minted ALM as collateral for user
```

### 6.3 Utilization

```
Utilization = poolBorrowed / poolDeposits

Max utilization: 100% (all deposited USDC can be borrowed)
```

When utilization is at max, new borrows are blocked. CDP suppliers who want to withdraw must wait for debt to be repaid or for fee harvests to add available stables.

---

## 7. Leverage Mechanics

### 7.1 Implicit Leverage

Users deposit only the volatile token. The protocol borrows an equal USD value of stablecoins, creating implicit 2x leverage:

```
Example at ETH = $2,000:
  User deposits:     1 WETH ($2,000)
  Protocol borrows:  ~2,000 USDC
  Total LP:          1 WETH + 2,000 USDC = $4,000
  Leverage:          $4,000 / $2,000 = 2x on WETH
```

### 7.2 How Leverage Affects Returns

**Fees:** The user earns Uniswap V3 trading fees on the full $4,000 position while only committing $2,000. Fee APY is effectively doubled (minus CDP share).

**Price Movement:**
- ETH +10%: LP impermanent loss is small on concentrated ranges. User's equity increases more than 10% due to leverage.
- ETH -10%: Impermanent loss is amplified. User's equity decreases faster, moving toward liquidation.

### 7.3 When Leverage Becomes Dangerous

The liquidation threshold is 103% collateral ratio. Working backwards:

```
Liquidatable when: collateralUSD < debtUSD * 1.03

At open: collateralUSD ~ 2 * debtUSD (200% ratio)
         headroom ~ 97% of debt value

This means ETH can drop roughly ~48.5% before liquidation
(exact threshold depends on IL and fee accumulation)
```

---

## 8. Fee Architecture

### 8.1 Fee Sources

All fees originate from Uniswap V3 trading fees earned by the ALM's LP positions.

### 8.2 Fee Split (on Rebalance)

When fees are collected during a rebalance:

```
Gross Fees (WETH + USDC from all three ranges)
  |
  |-- cdpFeeShareBps (10%) --> cdpOwedA, cdpOwedB (reserved in ALM)
  |-- protocolFeeShareBps (0%) --> treasuryOwedA, treasuryOwedB (reserved in ALM)
  |-- Remainder (90%) --> stays as idle balance, accrues to ALM token holders
```

### 8.3 Fee Flow to CDP Suppliers

```
1. Fees accrue in ALM as cdpOwedA (WETH) and cdpOwedB (USDC)
2. Keeper calls CDP.harvestFees()
3. CDP calls ALM.drainCdpFees() --> transfers cdpOwed tokens to CDP
4. CDP accumulates:
     earnedFeesStable += cdpOwedB   (USDC fees)
     earnedFeesVolatile += cdpOwedA (WETH fees)
5. On CDP withdrawal:
     - earnedFeesStable is included in totalAssets, boosting share price
     - earnedFeesVolatile is distributed proportionally to withdrawer
```

### 8.4 Fee Flow to Treasury

```
1. Fees accrue in ALM as treasuryOwedA, treasuryOwedB
2. Admin calls ALM.drainTreasuryFees(destination)
3. Tokens transferred to destination address
```

### 8.5 Fee Impact on ALM Pricing

The ALM token price includes the vault's share (90%) of uncollected fees. This means the ALM token appreciates between rebalances as trading fees accrue in the Uniswap positions, even before those fees are collected.

`totalHoldingsWithFees()` adds `grossPendingFees * vaultBps / 10000` to the base holdings. This is used for health factor calculations, ensuring positions aren't prematurely liquidated just because fees haven't been collected yet.

---

## 9. Oracle Integration

### 9.1 Chainlink Price Feeds

The protocol uses Chainlink for all USD price lookups:

**PriceFetcher.readUSD(feedAddress):**
```
1. Call latestRoundData() on the Chainlink aggregator
2. Validate: answer > 0 (not negative)
3. Validate: updatedAt != 0 && block.timestamp - updatedAt < 86,400 (24h staleness)
4. Normalize to WAD (18 decimals):
     If feed has 8 decimals: priceWAD = answer * 10^10
     If feed has 18 decimals: priceWAD = answer
```

### 9.2 TWAP Oracle (Manipulation Guard)

The protocol uses Uniswap V3's built-in TWAP oracle for manipulation protection:

**Rebalance TWAP check** (30-minute window):
```
1. Query pool.observe([1800, 0]) for tick cumulatives
2. twapTick = (cumulative[1] - cumulative[0]) / 1800
3. deviation = |spotTick - twapTick|
4. Revert if deviation > maxTwapDeviationTicks (500)
```

**Deposit/Withdraw TWAP check** (60-second window):
```
Same logic with a 60-second window and maxTwapDeviationTicks from config.
On failure during observe (pool has insufficient history), the check is skipped.
```

### 9.3 Where Oracles Are Used

| Context | Oracle | Purpose |
|---------|--------|---------|
| Health factor | Chainlink ETH/USD, USDC/USD | Value collateral and debt in USD |
| ALM token price | Chainlink (both feeds) | Price the LP token for collateral valuation |
| Liquidation | Chainlink (both feeds) | Compute seize amounts |
| CDP totalAssets | Chainlink (both feeds) | Value uncollected V3 fees in stable terms |
| Rebalance guard | Uniswap V3 TWAP (30min) | Prevent manipulation during rebalance |
| Deposit/Withdraw guard | Uniswap V3 TWAP (60s) | Prevent sandwich attacks |

---

## 10. Liquidation System

### 10.1 When is a Position Liquidatable?

A position is liquidatable when its health factor drops below 1e18 (1.0):

```
healthFactor = collateralUSD * 1e18 * 10000 / (debtUSD * liquidationThresholdBps)

Liquidatable when: healthFactor < 1e18
```

With `liquidationThresholdBps = 10300` (103%), this means the position is liquidatable when collateral value is less than 103% of debt value.

### 10.2 Liquidation Flow

**Call:** `Hub.liquidate(poolId, user, repayAmount)`

```
Step 1:  Hub pulls USDC from liquidator, transfers to Vault
Step 2:  Vault forwards USDC to CDP via seize()
Step 3:  CDP validates: healthFactor < 1e18
Step 4:  Cap repayAmount to 50% of user's debt (maxLiquidationCloseBps)
Step 5:  Compute ALM to seize:
           repayUSD   = normalize(repayAmount) * stablePrice / 1e18
           seizeUSD   = repayUSD * (10000 + 500) / 10000     // 5% bonus
           almSeized  = seizeUSD * 1e18 / almPrice
Step 6:  Cap almSeized to user's total collateral
Step 7:  Update CDP state:
           debts[user].owedStable -= repayAmount
           debts[user].collateralALM -= almSeized
           poolBorrowed -= repayAmount
           poolAvailable += repayAmount
Step 8:  Transfer ALM to liquidator
Step 9:  Vault transfers ALM to liquidator
Step 10: Hub burns proportional vault shares from user:
           sharesToBurn = userShares * almSeized / preSeizeCollateral
```

### 10.3 Bad Debt Handling

If liquidation exhausts all collateral but debt remains:

```
badDebt = remaining owedStable after collateral is gone

1. Absorb from earnedFeesStable:
     fromFees = min(badDebt, earnedFeesStable)
     earnedFeesStable -= fromFees

2. Remainder absorbs from poolDeposits (socialized loss):
     depositLoss = badDebt - fromFees
     poolDeposits -= min(depositLoss, poolDeposits)

3. Clear remaining debt:
     poolBorrowed -= badDebt
     totalOwedStable -= badDebt
     debts[user].owedStable = 0
```

This means in extreme scenarios, CDP suppliers bear the loss -- first from accumulated fees, then from principal.

### 10.4 Liquidation Parameters

| Parameter | Value | Effect |
|-----------|-------|--------|
| liquidationThresholdBps | 10,300 (103%) | Position liquidatable below this collateral ratio |
| liquidationBonusBps | 500 (5%) | Extra ALM given to liquidator as incentive |
| maxLiquidationCloseBps | 5,000 (50%) | Max debt repayable in single liquidation |

---

## 11. Health Factor Mathematics

### 11.1 Formula

```solidity
healthFactor = collateralUSD * 1e18 * 10000 / (debtUSD * liquidationThresholdBps)
```

Where:
```
collateralUSD = collateralALM * almPriceWAD / 1e18

debtUSD = normalize(owedStable, stableDecimals) * stablePriceWAD / 1e18
        = (owedStable * 10^12) * stablePriceWAD / 1e18    // for USDC (6 dec)

almPriceWAD = (holdingsA_WAD * volPriceWAD + holdingsB_WAD * stabPriceWAD) * 1e18 / almSupply
```

### 11.2 Interpretation

| Health Factor | Status |
|---------------|--------|
| type(uint256).max | No debt (safe) |
| >> 1e18 | Well-collateralized |
| ~1.5e18 | Moderate risk |
| 1e18 | At liquidation threshold |
| < 1e18 | Liquidatable |
| 0 | Fully underwater |

### 11.3 Two Levels of Health Factor

1. **CDP-level** (`LendingCore`): Per-user debt entry in the CDP. Used for direct collateral operations.
2. **Vault-level** (`AzothVaultLib`): Aggregate across the entire vault. Used for vault-level liquidation checks.

In practice, only one vault exists per pool, and it holds a single aggregate position in the CDP. The Hub maps individual users to vault shares, and the vault's aggregate health factor determines liquidation eligibility.

---

## 12. Token Mechanics

### 12.1 ALM Token (AzothALM -- ERC20)

| Property | Detail |
|----------|--------|
| Standard | ERC20 (Upgradeable) |
| Minted when | `addLiquidity()` -- proportional to deposited value |
| Burned when | `removeLiquidity()` -- pro-rata withdrawal from all ranges |
| Backed by | Uniswap V3 LP positions (3 ranges) + idle token balances |
| Use | Locked as collateral in CDP |
| Price | NAV-based: total holdings value / total supply |

**Supply cap:** Optional. If `supplyCap > 0`, minting reverts when `totalSupply() > supplyCap`.

### 12.2 Vault Shares (AzothVault -- ERC4626)

| Property | Detail |
|----------|--------|
| Standard | ERC4626 (underlying = volatile token) |
| Minted when | `depositFor()` via Hub |
| Burned when | `withdrawFor()` / `reduceFor()` via Hub / `liquidateFor()` |
| Value | Net equity: (collateral * ALM price - debt * stable price) / volatile price |
| Direct deposit | **Blocked** -- must go through Hub |

**totalAssets():**
```
if supply == 0: return 0
collateralUSD = totalCollateralALM * almPrice / 1e18
debtUSD = normalize(totalDebtStable, stableDecimals) * stablePrice / 1e18
if collateralUSD <= debtUSD: return 0
return fromUSD(collateralUSD - debtUSD, volatilePrice, volatileDecimals)
```

### 12.3 CDP Shares (AzothCDP -- ERC4626)

| Property | Detail |
|----------|--------|
| Standard | ERC4626 (underlying = stable token) |
| Minted when | Users deposit USDC |
| Burned when | Users withdraw USDC |
| Value | Share of pool: (available + borrowed + fees) / totalSupply |
| Yield | Comes from Uniswap V3 fee share (10%) + uncollected pending fees |

**totalAssets():**
```
base = poolAvailable + poolBorrowed + earnedFeesStable
     + engine.cdpOwedB()                      // ALM's harvested but unsent stable fees
     + engine.cdpPendingFeesInStable()         // uncollected V3 fees valued in stables
```

---

## 13. Security Model

### 13.1 Access Control

| Role | Who | Capabilities |
|------|-----|-------------|
| **Treasury (Guardian)** | Protocol multisig | Pause/unpause, upgrade proxies, emergency exit, drain treasury fees |
| **Admin** | Hub or Treasury | Set pool parameters, register pools, set keepers/routers |
| **Keeper** | Whitelisted bots | Execute rebalances, harvest fees |
| **Hub** | Single contract | Proxy user operations to Vault/CDP |
| **Vault** | Per-pool contract | Manage LP and debt in ALM/CDP |

### 13.2 Reentrancy Protection

All user-facing functions use `ReentrancyGuardUpgradeable` (`nonReentrant` modifier) across Hub, Vault, ALM, and CDP.

### 13.3 Oracle Safety

- **Staleness check:** Chainlink prices must be updated within 24 hours
- **Negative price check:** `answer > 0` required
- **TWAP guards:** Prevent manipulation during rebalance (30-min window) and deposits/withdrawals (60-sec window)

### 13.4 Slippage Protection

- **User-level:** `minShares` on deposit, `minVolatileOut` on withdrawal
- **ALM-level:** `minA`, `minB` on add/remove liquidity
- **Keeper-level:** `minReceived` on swap rebalance
- **Swap router whitelist:** Only approved routers can be used for swaps

### 13.5 Emergency Mechanisms

- **emergencyExitPool():** Guardian can drain all Uniswap positions and zero all range boundaries. Tokens remain in ALM as idle balance.
- **Pause:** Each contract (Hub, Vault, ALM, CDP) can be independently paused.
- **Supply cap:** ALM minting can be capped to limit protocol exposure.

### 13.6 Upgradeability

All core contracts use UUPS proxy pattern. Only the treasury can authorize upgrades. Viewer contracts are not proxied and can be redeployed freely.

---

## 14. Protocol Parameters

### 14.1 Global Parameters (AzothConfig)

| Parameter | Default | Range | Description |
|-----------|---------|-------|-------------|
| `cdpFeeShareBps` | 1,000 (10%) | 0--10,000 | % of Uniswap fees directed to CDP suppliers |
| `protocolFeeShareBps` | 0 (0%) | 0--10,000 | % of Uniswap fees directed to treasury |
| `liquidationThresholdBps` | 10,300 (103%) | any uint24 | Collateral ratio below which liquidation is allowed |
| `liquidationBonusBps` | 500 (5%) | 0--10,000 | Bonus ALM given to liquidators |
| `maxLiquidationCloseBps` | 5,000 (50%) | 0--10,000 | Max % of debt repayable per liquidation |
| `rebalanceCooldownSeconds` | 3,600 (1hr) | any uint32 | Minimum time between rebalances |
| `twapWindowSeconds` | 1,800 (30min) | any uint32 | TWAP observation window for rebalance guard |
| `maxTwapDeviationTicks` | 500 | any int24 | Max spot-TWAP deviation allowed |
| `minTickMovement` | 10 | any int24 | Minimum tick drift to allow rebalance |
| `maxSwapSlippageBps` | 100 (1%) | 0--10,000 | Max slippage on rebalance swaps |
| `maxUtilizationBps` | 10,000 (100%) | 0--10,000 | Max borrowing utilization ratio |

### 14.2 Per-Pool Parameters

| Parameter | WETH/USDC Value | Description |
|-----------|----------------|-------------|
| `wideRangeTicks` | 5,310 | Half-width of wide range in ticks |
| `baseRangeTicks` | 2,630 | Half-width of base range in ticks |
| `limitRangeTicks` | 490 | Half-width of limit range in ticks |
| `wideWeightBps` | 1,000 (10%) | Fraction of volatile allocated to wide range |
| `tickSpacing` | from pool | Uniswap V3 tick spacing (e.g., 10 for 0.05% pool) |

**Constraints enforced on registration:**
- `wideRangeTicks > baseRangeTicks > limitRangeTicks`
- All must be divisible by `tickSpacing`
- `wideWeightBps <= 10,000`

---

## 15. Deployment Addresses (Arbitrum)

| Contract | Address |
|----------|---------|
| AzothConfig | `0x68A1FedF8F2D1506B379f665Ae61194c204a3bee` |
| AzothHub | `0xb850754642EA4b0649C4e2e23Bd46ABcaCB0b39A` |
| AzothALM | `0x0c7df53ec32B9f268147dE5b4CB236851F05f774` |
| AzothCDP | `0x14aCf5FEC927F57c0dBeb4944bBDC2Ef024b393B` |
| AzothVault | `0xAb0c6CdBB3E8BeFC5b25F8865eE93788B7d682B7` |
| EngineViewer | `0x6A89695c2A06cb7973F5eE5CF3e5865CDF21D48a` |
| LendingViewer | `0xD856BdBE72E711360294f650A8b531ae2860B6E7` |
| HubViewer | `0x8ccfACaD4cB388c681D2eAa7831DB63DB8A08227` |
| AzothLens | `0x079b53F0d3550623d289c922B85BD9C4Fcb51373` |

**Pool Tokens:**
| Token | Address |
|-------|---------|
| WETH (volatile) | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` |
| USDC (stable) | `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` |
| Uniswap V3 Pool | `0xC6962004f452bE9203591991D15f6b388e09E8D0` |

**Chainlink Feeds:**
| Feed | Address |
|------|---------|
| ETH/USD | `0xe4dF63Bf89fD868A899F2422B030709FD79Be921` |
| USDC/USD | `0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd` |

---

## 16. Full Mathematical Reference

### 16.1 Uniswap V3 Liquidity Math

**Liquidity from token0 (volatile):**
```
L = amount0 * sqrt(P_current) * sqrt(P_upper) / (sqrt(P_upper) - sqrt(P_current))
```

**Token1 (stable) from liquidity:**
```
amount1 = L * (sqrt(P_current) - sqrt(P_lower))
```

**Stable for volatile (stableForVolatile):**
```
baseA = amountA * (10000 - wideWeightBps) / 10000
wideA = amountA - baseA

stableNeeded = ratioB(baseA, sqrtPrice, center - baseHalf, center + baseHalf)
             + ratioB(wideA, sqrtPrice, center - wideHalf, center + wideHalf)

Where ratioB(amountA, sqrtPrice, lower, upper):
  L = liquidityForAmount0(sqrtPrice, sqrtUpper, amountA)
  return getAmount1(sqrtLower, sqrtPrice, L)
```

### 16.2 ALM Token Price

```
almPrice = (valueA + valueB) * 1e18 / totalSupply

valueA = normalize(holdingsA, decA) * volPrice / 1e18
valueB = normalize(holdingsB, decB) * stabPrice / 1e18

holdingsA = wide_A + base_A + limit_A + idle_A
holdingsB = wide_B + base_B + limit_B + idle_B

idle = tokenBalance - treasuryOwed - cdpOwed
```

### 16.3 Health Factor

```
healthFactor = collateralUSD * 1e18 * 10000 / (debtUSD * liqThresholdBps)

collateralUSD = collateralALM * almPrice / 1e18
debtUSD = (owedStable * 10^(18 - stableDec)) * stablePrice / 1e18
```

### 16.4 Liquidation Seize

```
repayUSD = normalize(repayAmount, stableDec) * stablePrice / 1e18
seizeUSD = repayUSD * (10000 + liquidationBonusBps) / 10000
almSeized = min(seizeUSD * 1e18 / almPrice, userCollateral)
```

### 16.5 Vault Share Price

```
totalAssets = max(0, collateralUSD - debtUSD) / volatilePrice  [in volatile terms]
sharePrice = totalAssets * 1e18 / totalSupply
```

### 16.6 CDP Share Price

```
totalAssets = poolAvailable + poolBorrowed + earnedFeesStable
            + cdpOwedB + cdpPendingFeesInStable
sharePrice = totalAssets / totalSupply  [in USDC terms]
```

### 16.7 Tick Alignment

```
alignDown(tick, spacing):
  if tick >= 0: (tick / spacing) * spacing
  else:         ((tick - spacing + 1) / spacing) * spacing

alignNearest(tick, spacing):
  floor = alignDown(tick, spacing)
  ceil = floor + spacing
  return (tick - floor <= ceil - tick) ? floor : ceil

clamp(tick, maxTick):
  return max(-maxTick, min(maxTick, tick))
```

### 16.8 Token Math

```
normalize(amount, dec):     amount * 10^(18 - dec)     [to WAD]
denormalize(wad, dec):      wad / 10^(18 - dec)        [from WAD]
toUSD(amount, price, dec):  normalize(amount, dec) * price / 1e18
fromUSD(value, price, dec): denormalize(value * 1e18 / price, dec)
```
