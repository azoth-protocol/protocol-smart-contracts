# Azoth Protocol — User Flows

## Architecture

```
                    ┌─────────┐
                    │  Users  │
                    └────┬────┘
            deposit WETH │ ▲ withdraw WETH
                         ▼ │
                    ┌─────────┐
                    │   Hub   │  (thin router, tracks per-user stakes)
                    └────┬────┘
         transfer WETH  │ ▲ return WETH
                         ▼ │
                 ┌────────────────┐
                 │  AzothVault    │  ERC4626 (WETH underlying)
                 │  (share token) │  borrow → LP → lock cycle
                 └───┬───────┬───┘
          borrow/    │       │    add/remove
          repay USDC │       │    liquidity
                     ▼       ▼
              ┌─────────┐ ┌─────────┐
   Suppliers→ │   CDP   │ │   ALM   │ → Uniswap V3 LP
    (USDC)    │ (ERC4626)│ │(ERC20)  │
              └─────────┘ └─────────┘
```

---

## Flow 1: Open Position (Deposit WETH)

**Example: Alice deposits 1 WETH (~$2,048)**

```
Alice → Hub.open(poolId, 1 WETH, 0)
```

| Step | Contract | Action |
|------|----------|--------|
| 1 | **Hub** | Pulls 1 WETH from Alice's wallet |
| 2 | **Hub** | Transfers 1 WETH to Vault |
| 3 | **Vault** | TWAP sanity check — revert if spot vs 1-min TWAP diverges > 1% |
| 4 | **Vault** | Passive rebalance ALM so wide+base ranges are balanced around current tick |
| 5 | **Vault** | Reads pool price (sqrtPriceX96) to compute exact USDC borrow |
| 6 | **Vault** → **CDP** | `openDebt(vault, ~2048 USDC)` — CDP sends USDC to Vault |
| 7 | **Vault** → **ALM** | Adds tokens directly into wide + base ranges (50/50 split) |
| 8 | **Vault** → **ALM** | Any remainder goes into single-sided limit order |
| 9 | **Vault** → **CDP** | `lockCollateral(vault, almTokens)` — locks LP as collateral |
| 10 | **Vault** | Mints vault shares to Alice |
| 11 | **Hub** | Records stake: `{depositedVolatile: 1 WETH, vaultShares: X, openedAt: now}` |

**Result:** Alice holds vault shares. Her WETH is in Uniswap V3 LP earning fees.

---

## Flow 2: Close Position (Full Withdraw)

**Example: Alice closes her entire position**

```
Alice → Hub.close(poolId, 0)
```

| Step | Contract | Action |
|------|----------|--------|
| 1 | **Hub** | Reads Alice's vault shares from stake |
| 2 | **Hub** → **Vault** | `withdrawFor(alice, allShares, 0)` |
| 3 | **Vault** | TWAP sanity check |
| 4 | **Vault** | Computes proportional: ALM to unlock, debt to repay |
| 5 | **Vault** → **CDP** | `unlockCollateral(vault, almTokens)` |
| 6 | **Vault** → **ALM** | `removeLiquidity(almTokens)` → returns ~1.01 WETH + ~2,060 USDC |
| 7 | **Vault** → **CDP** | `settleDebt(vault, 2048 USDC)` — repays borrowed amount |
| 8 | **Vault** → **Hub** | Transfers ~1.01 WETH |
| 9 | **Vault** → **Alice** | Transfers ~12 USDC excess (LP fees) |
| 10 | **Hub** → **Alice** | Forwards WETH to Alice |
| 11 | **Hub** | Deletes Alice's stake |

**Result:** Alice gets back ~1.01 WETH + ~12 USDC (profit from LP fees).

---

## Flow 3: Reduce Position (Partial Withdraw)

**Example: Alice removes half her position**

```
Alice → Hub.reduce(poolId, halfShares, 0)
```

Same as close but proportional:
- Burns `halfShares` only
- Unlocks proportional ALM = `totalCollateralALM * halfShares / totalSupply`
- Repays proportional debt = `totalDebtStable * halfShares / totalSupply`
- Returns proportional WETH + excess USDC
- Alice keeps remaining shares

---

## Flow 4: Top Up (Add Collateral)

**Example: Alice adds 0.5 WETH + 500 USDC to improve health factor**

```
Alice → Hub.topUp(poolId, 0.5 WETH, 500 USDC)
```

| Step | Contract | Action |
|------|----------|--------|
| 1 | **Hub** | Pulls 0.5 WETH + 500 USDC from Alice |
| 2 | **Hub** | Transfers both to Vault |
| 3 | **Vault** → **ALM** | `addLiquidity(0.5 WETH, 500 USDC)` → more LP tokens |
| 4 | **Vault** → **CDP** | `lockCollateral(vault, newAlmTokens)` |

**Result:** More collateral, same debt. Health factor improves. Share price increases for ALL holders.

---

## Flow 5: Pay Down Debt

**Example: Alice repays 500 USDC of the vault's debt**

```
Alice → Hub.payDown(poolId, 500 USDC)
```

| Step | Contract | Action |
|------|----------|--------|
| 1 | **Hub** | Pulls 500 USDC from Alice |
| 2 | **Hub** | Transfers to Vault |
| 3 | **Vault** → **CDP** | `settleDebt(vault, 500 USDC)` |

**Result:** Same collateral, less debt. Health factor improves. Share price increases for all holders.

---

## Flow 6: Supply USDC to CDP (Lending)

**Example: Carol supplies 10,000 USDC**

```
Carol → CDP.deposit(10000 USDC, carol)
```

Standard ERC4626:
- CDP pulls USDC from Carol
- Mints azCDP shares
- USDC becomes available for vault borrowing
- Carol earns yield from borrowing interest

---

## Flow 7: Withdraw USDC from CDP

```
Carol → CDP.redeem(allShares, carol, carol)
```

Standard ERC4626 redeem. Carol gets back USDC + earned fees.

---

## Flow 8: Liquidation

**Example: ETH crashes to $800. Vault becomes undercollateralized.**

```
Eve → Hub.liquidate(poolId, alice, 500 USDC)
```

| Step | Contract | Action |
|------|----------|--------|
| 1 | **Hub** | Pulls 500 USDC from Eve (liquidator) |
| 2 | **Hub** | Transfers to Vault |
| 3 | **Vault** → **CDP** | `seize(vault, 500 USDC)` |
| 4 | **CDP** | Checks health factor < 1 |
| 5 | **CDP** | Caps repay at `maxLiquidationCloseBps` (50%) |
| 6 | **CDP** | Calculates ALM to seize with liquidation bonus (5%) |
| 7 | **Vault** | Transfers seized ALM to Eve |

**Result:** Eve paid 500 USDC, received ALM worth ~525 USDC. All shareholders' share price drops proportionally (shared-risk model).

---

## Security: TWAP Guard

Every deposit and withdrawal checks that the Uniswap spot price doesn't deviate more than 1% from the 1-minute TWAP. This prevents flashloan-based pool manipulation attacks:

```
spotTick vs twapTick(60 seconds) → if |delta| > 1% → revert TwapDeviation()
```

---

## Key Design Decisions

1. **Vault is the single CDP borrower** — all users share one health factor
2. **Pool-price-based borrow** — uses Uniswap sqrtPrice, not oracle, for exact USDC borrow
3. **Pre-deposit rebalance** — passive rebalance ensures balanced LP ranges before deposit
4. **TWAP guard** — prevents flashloan manipulation on deposit/withdraw
5. **Shared risk** — liquidation affects all shareholders proportionally through share price
