# Azoth Protocol

Leveraged yield protocol for Uniswap V3. Deposit a single volatile asset (e.g., WETH), borrow stablecoins, deploy 2x leveraged liquidity, and earn amplified trading fees while preserving full market exposure.

**Chain:** Arbitrum One | **Pool:** WETH/USDC 0.05% | **Solidity:** 0.8.26 | **Framework:** Foundry

---

## Architecture

```
                      USER DEPOSITS 1 WETH ($2,170)
                                │
                                ▼
               ┌────────────────────────────────┐
               │       ATHANOR (ERC-4626)       │
               │  1. Borrows $2,170 USDC from   │
               │     Arcanum                    │
               │  2. Deposits WETH + USDC into  │
               │     Transmuter                 │
               │  3. Posts LP tokens as         │
               │     collateral to Arcanum      │
               └──────────┬───────────┬─────────┘
                          │           │
                ┌─────────▼──┐   ┌────▼──────────┐
                │ TRANSMUTER │   │    ARCANUM    │
                │ (ERC-20 LP)│   │ (Lending Pool)│
                │            │   │               │
                │ WIDE  10%  │   │ Collateral:   │
                │ BASE  90%  │   │  LP tokens    │
                │ LIMIT rest │   │ Debt: USDC    │
                └─────┬──────┘   └───────┬───────┘
                      │                  │
                      └───── Fees ───────┘
                        10% of both tokens -> Arcanum suppliers
                        90% of both tokens -> compounded in Transmuter
```

| Contract | Layer | Role | Standard |
|----------|-------|------|----------|
| **Quintessence** | Periphery | Single entry point for users across all registered pools | UUPS |
| **Athanor** | Core | Single-asset deposit vault, orchestrates leverage lifecycle | ERC-4626, UUPS |
| **Transmuter** | Core | Automated Liquidity Manager. 3-position Uniswap V3 strategy | ERC-20 LP, UUPS |
| **Arcanum** | Core | Lending pool. Stablecoin suppliers earn yield, vault borrows | UUPS |
| **Pythia** | Core | Chainlink wrapper. Normalizes prices to 18-decimal WAD | UUPS |
| **AzothLens** | Periphery | Read-only data aggregator for UI/analytics. Single call for full protocol state | Immutable |

---

## Router (Periphery)

`Quintessence` is the recommended entry point for all user interactions. It works like the Uniswap Router: one contract, multiple pools, everything routed by a `poolId`.

**Admin** registers a new pool with a single call:

```solidity
uint256 poolId = router.registerPool(address(vault)); // returns 0, 1, 2, …
```

**Users** interact with any pool using its `poolId`. They only ever need to approve the router — not each individual vault.

| Action | Approval needed | Router call |
|--------|----------------|-------------|
| Deposit | router for volatile (WETH) | `router.deposit(poolId, amount, receiver)` |
| Mint exact shares | router for volatile (WETH) | `router.mint(poolId, shares, receiver)` |
| Redeem shares | router for vault ERC-20 shares | `router.redeem(poolId, shares, receiver)` |
| Withdraw assets | router for vault ERC-20 shares | `router.withdraw(poolId, assets, receiver)` |
| Withdraw (swap) | router for vault ERC-20 shares | `router.withdrawWithSwap(poolId, shares, slipBps, swapper, debtPayload, residualPayload, receiver)` |
| Add collateral | router for volatile + stable | `router.addCollateral(poolId, volatileAmount, stableAmount)` |
| Repay debt | router for stable (USDC) | `router.repayDebt(poolId, amount)` |

**Pool admin** (vault owner) controls the swapper whitelist on each vault directly:

```bash
cast send $VAULT "setAllowedSwapper(address,bool)" 0x111...65 true   # 1inch V6
```

The router is also UUPS upgradeable and holds zero funds at rest — tokens pass through only during an active call.

---

## Lens (Read-Only Data Aggregator)

`AzothLens` is a stateless, immutable contract that aggregates read-only data from all protocol contracts in a single call. Designed for UI, analytics dashboards, and monitoring tools.

**No proxy, no ownership, no upgrades** — deploy once and use forever. If the protocol adds new view functions, deploy a new lens.

| Function | Returns | Use Case |
|----------|---------|----------|
| `getPoolCount()` | `uint256` | Number of registered pools |
| `getAllPools()` | `PoolOverview[]` | Overview of every pool in one call |
| `getPoolOverview(poolId)` | `PoolOverview` | Tokens, TVL, equity, CR, ALM totals, CDP state, liquidation params |
| `getFullPoolData(poolId)` | `FullPoolData` | Overview + strategy config + oracle prices + position breakdowns + exchange rates |
| `getStrategyConfig(poolId)` | `StrategyConfig` | Wide/base/limit thresholds, fee split, rebalance period, TWAP config |
| `getUserPosition(poolId, user)` | `UserPoolPosition` | Shares, equity USD, proportional debt/collateral, redeemable assets |
| `getSupplierPosition(poolId, user)` | `SupplierPosition` | Supplied amount + pending stable & volatile fee yield |
| `getUserPortfolio(user)` | `UserPortfolio` | All non-zero vault + supply positions across all pools |
| `getUserPositions(poolIds, user)` | `UserPoolPosition[]` | Batch vault positions |
| `getSupplierPositions(poolIds, user)` | `SupplierPosition[]` | Batch supplier positions |
| `getPoolPrices(poolId)` | `(uint256, uint256)` | Volatile + stable oracle prices (WAD) |
| `getActiveVaultPositions(user)` | `UserPoolPosition[]` | Only pools where user holds vault shares > 0 |
| `getActiveCDPPositions(user)` | `SupplierPosition[]` | Only pools where user has supplied stables > 0 |

**Frontend usage (viem):**

```typescript
const poolData = await lens.read.getFullPoolData([0n]);
// poolData.overview.totalEquityUSD    → total vault equity in WAD
// poolData.overview.collateralRatio   → CR in WAD (e.g. 2e18 = 200%)
// poolData.overview.claimedFees0      → cumulative WETH fees collected
// poolData.overview.unclaimedFees0    → pending WETH fees in Uni V3
// poolData.strategy.cdpFeeShare       → fee split (100_000 = 10%)
// poolData.volatilePrice              → ETH price in WAD
// poolData.vaultSharePrice            → 1 vault share = X WETH (WAD)
// poolData.almSharePriceUSD           → 1 ALM share value in USD (WAD)
// poolData.wide / .base / .limit      → per-position token breakdowns

const portfolio = await lens.read.getUserPortfolio([userAddress]);
// portfolio.vaultPositions[0].equityUSD
// portfolio.supplyPositions[0].pendingStableFees
// portfolio.supplyPositions[0].pendingVolatileFees
```

### Event Indexing (Backend)

Every vault deposit, withdrawal, and swap-withdrawal emits a `PriceSnapshot` event alongside the standard ERC-4626 events. This allows backends to index share prices without additional RPC calls.

```solidity
event PriceSnapshot(uint256 vaultSharePrice, uint256 almSharePriceUSD);
// vaultSharePrice  → 1 vault share in volatile tokens (WAD, e.g. 1.05e18 = 1.05 WETH/share)
// almSharePriceUSD → 1 ALM LP share value in USD (WAD, e.g. 4200e18 = $4,200/share)
```

```typescript
// viem example — watch for PriceSnapshot events
const logs = await publicClient.getLogs({
  address: vaultAddress,
  event: parseAbiItem('event PriceSnapshot(uint256 vaultSharePrice, uint256 almSharePriceUSD)'),
  fromBlock: 'latest',
});
// logs[0].args.vaultSharePrice → bigint (WAD)
// logs[0].args.almSharePriceUSD → bigint (WAD)
```

---

## How It Works

### Deposit

1. User deposits WETH into `Athanor`
2. Vault borrows equivalent USDC from `Arcanum`
3. Vault deposits both tokens into `Transmuter`, gets LP tokens
4. LP tokens posted as collateral in Arcanum
5. User receives vault shares (equity = collateral - debt)

**Result:** 2x leveraged LP. Full WETH exposure preserved.

### Fee Accrual

Transmuter earns Uniswap V3 trading fees on the full leveraged capital. During each rebalance:
- **90%** of both WETH and USDC fees are compounded back into positions
- **10%** of both WETH and USDC fees sent to Arcanum for stablecoin suppliers (with `notifyFees()` to update dual fee accumulators)

Suppliers earn yield in both tokens — USDC and WETH — proportional to their share of total supply.

No protocol fees. No hidden charges.

### Withdrawal

Two withdrawal paths:

**Standard (`withdraw`/`redeem`)** — ERC-4626 compliant:
1. Burns user's vault shares
2. Withdraws proportional Transmuter LP collateral from Arcanum
3. Transmuter removes all liquidity, re-places remaining (passive rebalance)
4. Repays USDC debt from available stables
5. Returns WETH + any leftover USDC to user

**Single-Asset (`withdrawWithSwap`)** — returns only WETH:
1. Burns user's vault shares, unwinds Transmuter position
2. Repays USDC debt from available stables
3. If stables are short: swaps WETH→USDC via whitelisted DEX aggregator using `debtCoverPayload`
4. Swaps any remaining USDC→WETH via aggregator using separate `residualSwapPayload`
5. Returns **only WETH** to user

Each swap direction uses a dedicated payload to prevent reusing the same route for opposite directions. The aggregator swaps are protected by: owner-whitelisted swapper addresses, oracle-enforced minimum outputs, balance snapshot validation, slippage caps (max 10%), and allowance cleanup after every swap.

### CR Management

Users maintain their collateral ratio with two functions:

| Function | Effect |
|----------|--------|
| `addCollateral(wethAmount, usdcAmount, receiver)` | Deposits WETH + USDC as collateral (no borrowing). Increases collateral without increasing debt, pushing CR above 200%. Unused tokens refunded. |
| `repayDebt(usdcAmount, receiver)` | Pays down USDC debt directly. Collateral unchanged, debt decreases, CR increases. |

Both functions mint vault shares to `receiver` proportional to the USD value added.

**Example — CR improvement:**
```
Initial:  $4,000 collateral / $2,000 debt = 200% CR
After addCollateral(1 WETH + 2000 USDC):
          $8,000 collateral / $2,000 debt = 400% CR  (no new debt)
After repayDebt(1000 USDC):
          $8,000 collateral / $1,000 debt = 800% CR  (debt reduced)
```

---

## Transmuter: Three-Position Strategy

Capital is deployed across three concurrent Uniswap V3 positions:

| Position | Allocation | Range | Purpose |
|----------|-----------|-------|---------|
| **Wide** | 10% | ~5300 ticks | Safety net. Always in range during large moves |
| **Base** | 90% | ~2230 ticks | Primary fee earner. Concentrated for max capture |
| **Limit** | Excess | ~490 ticks | Single-sided. Converts leftover tokens passively |

### Rebalancing

**On every deposit/withdraw (vault-only, TWAP-protected):**
- TWAP deviation check prevents manipulation before any position changes
- Transmuter removes all liquidity from all 3 positions
- Collects accrued fees, distributes 10/90 split on both WETH and USDC fees
- Re-places all positions at current price with updated balances
- Every capital flow acts as a passive rebalance

**Passive** (keeper-triggered, every 1-4 hours):
- Same as above: withdraws all, collects fees, splits 10/90, redeploys at current price
- No swaps. Zero IL crystallization. Gas only (~$0.50 on L2)

**Active** (keeper-triggered, when imbalance is significant):
- Two-pass rebalance with an external aggregator swap:
  1. Collapse all positions (wide + base + limit)
  2. Deploy wide + base; route the residual token imbalance through a whitelisted DEX aggregator
  3. TWAP integrity check after the swap
  4. Pull back wide + base
  5. Cleanly redeploy all three tiers from the now-balanced reserves
- TWAP checked before and after to prevent manipulation

### TWAP Protection

Every rebalance, deposit, and withdraw verifies: `|spotTick - twapTick| <= 500 ticks` (10-minute TWAP). Prevents sandwich attacks during any position change.

---

## Arcanum: Lending Pool

**Supply side:** Stablecoin holders deposit USDC and earn yield from 10% of **both** WETH and USDC trading fees. The Transmuter calls `notifyFees(stableFees, volatileFees)` to update dual fee accumulators after each transfer. Suppliers claim both tokens via `claimFees()`. Only the Transmuter (ALM token) is authorized to call `notifyFees()`.

**Borrow side:** Only authorized borrowers (Athanor) can borrow against Transmuter LP collateral.

### Collateral Ratio Dynamics

| ETH Price Change | ~CR | Status |
|-----------------|-----|--------|
| 0% (entry) | 200% | Healthy |
| +20% | ~227% | Very healthy |
| -20% | ~173% | Healthy |
| -40% | ~140% | Warning |

**Liquidation:** Positions below 130% CR can be liquidated. Liquidators repay debt and receive collateral + 5% bonus. Valuation uses Chainlink (not pool price).

---

## Oracle

Wraps Chainlink-compatible price feeds. All prices normalized to 18-decimal WAD.

| Token | Feed | Address |
|-------|------|---------|
| WETH | ETH/USD SVR | `0xe4dF63Bf89fD868A899F2422B030709FD79Be921` |
| USDC | USDC/USD SVR | `0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd` |

Oracle is independent of pool price. Pool manipulation does not affect CR calculations.

---

## Addresses (Arbitrum)

### Protocol Contracts

| Contract | Proxy | Implementation |
|----------|-------|----------------|
| Pythia | `0xA5523BA015476c7A25c48F7F54b6B8fE19D22169` | `0x736D236d01C912999124E496B68c0212db24E556` |
| Transmuter | `0xF923Fb21ecF2073fC47bb057E62Ef4506C0c6D5F` | `0x2F92b92F8BCF62420F606158599DE495fffBEF30` |
| Arcanum | `0x50f58D166436747445aAA22A66945a471199BA87` | `0xd85c1B49C0a7316D395bBd59C2d4caBC8e4B35B0` |
| Athanor | `0xF24927d3A77a843E3aA322466d768F03a169C7eA` | `0xdeea71Bbb9652546Cb419826167b7f6fb9764a67` |
| Quintessence | `0x89d67f05BF8d993d7Cbc991539709B09524eA0F9` | `0x7a5Bd8C6B95736cF49Ea0eB9c2C0c2315534f449` |
| AzothLens (immutable) | — | `0x3408Ebf458D87F5f5d554A8520c78Aa9Bd1D9A44` |

### External Dependencies

| Contract | Address |
|----------|---------|
| Uniswap V3 Pool (WETH/USDC 0.05%) | `0xC6962004f452bE9203591991D15f6b388e09E8D0` |
| WETH (token0) | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` |
| USDC (token1) | `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` |

### Roles

| Role | Address |
|------|---------|
| Owner | `0x87417D0e2EEE919985C0E94903804a5f11Ab81eA` |
| Keeper | `0x87417D0e2EEE919985C0E94903804a5f11Ab81eA` |

---

## Project Structure

Each contract lives in its own folder alongside a companion library that holds its pure math logic. This keeps contracts readable (orchestration only) and libraries independently testable.

```
src/
├── vault/
│   ├── Athanor.sol          ERC-4626 leveraged deposit vault
│   └── AthanorLib.sol            Pure math: equity, price conversions, token sorting
├── alm/
│   ├── Transmuter.sol            3-position Uniswap V3 liquidity manager
│   └── TransmuterLib.sol              Pure math: shares, liquidity, tick utils, TWAP
├── cdp/
│   ├── Arcanum.sol            Collateralized lending pool
│   └── ArcanumLib.sol              Pure math: fee accrual, CR, liquidation sizing
├── oracle/
│   ├── Pythia.sol         Chainlink price oracle wrapper
│   └── PythiaLib.sol           Pure: price normalization, staleness check, USD value
├── router/
│   └── Quintessence.sol         Periphery router — single user entry point for all pools
├── lens/
│   └── AzothLens.sol            Read-only data aggregator for UI/analytics
├── interfaces/
│   ├── IAthanor.sol
│   ├── ITransmuter.sol
│   ├── IArcanum.sol
│   ├── IPythia.sol
│   └── IQuintessence.sol
└── libraries/
    └── AzothErrors.sol         Shared custom errors for all contracts

test/
├── helpers/
│   ├── BaseTest.sol            Deploys full stack on Arbitrum fork
│   └── SwapHelper.sol          Generates real trading volume
├── unit/
│   ├── Transmuter.t.sol        ALM core: deposit, withdraw, rebalance, positions
│   ├── Arcanum.t.sol           CDP: supply, borrow, repay, collateral, CR
│   ├── Athanor.t.sol           Vault: deposit, withdraw, addCollateral, repayDebt
│   ├── Pythia.t.sol            Oracle: feeds, staleness, upgradeability
│   ├── Quintessence.t.sol      Router: routing, CR management, multi-pool
│   ├── FeeAccounting.t.sol     Fee accrual, compounding, upgrade safety, profitability
│   └── AzothLens.t.sol         Lens: pool data, positions, fees, share prices
├── integration/
│   ├── Security.t.sol          TWAP, oracle, access control, donation attacks
│   ├── PriceScenarios.t.sol    Pool price moves, sell/buy pressure, volatile markets
│   ├── RealWorldSimulation.t.sol  Multi-cycle simulations, APY, protocol growth
│   └── ProductionReadiness.t.sol  Value preservation, ERC-4626 accuracy
└── invariant/
    ├── ALMExhaustive.t.sol     Share price, dilution, positions, edge cases
    ├── VaultExhaustive.t.sol   Leverage, multi-user, CR management
    └── CDPExhaustive.t.sol     Liquidation, supplier accounting, borrow limits
```

### Library Design

All library functions are `external` — deployed as separate contracts and called via DELEGATECALL. This reduces the bytecode size of calling contracts at a small gas overhead. Each library is purely stateless; state is always owned by the contract and passed as arguments.

| Library | Extracted Functions |
|---------|-------------------|
| **AthanorLib** | `totalEquityUSD`, `toStableAmount`, `stableToVolatileMin`, `sortAmounts`, `unsortAmounts`, `calcRepayShares`, `calcDebtCoverMaxIn`, `calcProportionalUnwind`, `calcExpectedALMOut` |
| **TransmuterLib** | `calcSharesAndAmounts`, `liquidityForAmounts`, `amountsForLiquidity`, `floorTick`, `boundTick`, `checkTwap`, `computeTotalAmounts`, `computePositionBounds`, `decideLimitOrder` |
| **ArcanumLib** | `pendingFees`, `newFeeDebt`, `collateralRatio`, `stableToUSD`, `calcSeizeAmount` |
| **PythiaLib** | `validateAnswer`, `normalizePrice`, `tokenValueUSD` |

---

## Testing

All 211 tests run against an **Arbitrum mainnet fork** pinned at block `445441371`. Tests verify end-to-end protocol mechanics including fee distribution, share price volatility, rebalancing, router routing, price scenarios, and security properties.

### Setup

```bash
# Install dependencies
forge install

# Create .env file
echo "ARB_RPC_URL=https://arb-mainnet.g.alchemy.com/v2/YOUR_KEY" > .env
echo "FORK_BLOCK_NUMBER=445441371" >> .env

# Source environment and run tests
source .env && forge test -vv
```

### Test Execution

```bash
# Run all tests
source .env && forge test -vv

# Run by category
source .env && forge test --match-path test/unit/ -vv          # unit tests
source .env && forge test --match-path test/integration/ -vv   # integration tests
source .env && forge test --match-path test/invariant/ -vv     # invariant tests

# Run specific test suite
source .env && forge test --match-contract AthanorTest -vv

# Run specific test with trace
source .env && forge test --match-test test_depositAndWithdraw -vvv

# Gas profiling
source .env && forge test --gas-report
```

### 211 Tests Across 15 Suites

| Suite | Tests | Coverage |
|-------|-------|----------|
| **unit/Pythia.t.sol** | 6 | Chainlink feeds, staleness, upgradeability |
| **unit/Athanor.t.sol** | 12 | Deposit, withdraw, addCollateral (CR > 200%), repayDebt (CR > 200%), combined CR management |
| **unit/Transmuter.t.sol** | 7 | Deposit, withdraw, rebalance, positions, access control |
| **unit/Arcanum.t.sol** | 10 | Supply, borrow, repay, collateral, CR formula, withdrawal blocking |
| **unit/Quintessence.t.sol** | 16 | Pool registration, routing, deactivation, CR management, multi-pool |
| **unit/FeeAccounting.t.sol** | 12 | Unclaimed fees, CDP fee split, compounding, profitability, upgrade safety |
| **unit/AzothLens.t.sol** | 26 | Pool data, positions, fees, share price monotonic increase, portfolio |
| **debug/DebugActiveRebalance.t.sol** | 47 | Passive & active rebalance (two-pass), fee distribution, value preservation, setters, edge cases |
| **integration/Security.t.sol** | 15 | TWAP protection, oracle independence, access control, donation attacks |
| **integration/PriceScenarios.t.sol** | 10 | Sell/buy pressure, volatile markets, fees + price drop, position re-centering |
| **integration/RealWorldSimulation.t.sol** | 9 | Multi-cycle fee accrual, APY, protocol growth, fairness |
| **integration/ProductionReadiness.t.sol** | 8 | Value preservation, clean state, ERC-4626 preview accuracy |
| **invariant/ALMExhaustive.t.sol** | 10 | Share price integrity, dilution, proportional withdrawal, edge cases |
| **invariant/VaultExhaustive.t.sol** | 11 | Leverage ratio, multi-user ordering, CR management, edge cases |
| **invariant/CDPExhaustive.t.sol** | 12 | Liquidation flow, supplier accounting, borrow limits, access control |

### Key Test Scenarios

#### Vault Share Price Volatility
```solidity
test_vaultSharePrice_correlatesWithALM()
- User deposits WETH → mints vault shares
- Transmuter earns trading fees → increases position value
- Share price = (Transmuter value × 0.9) / total shares
- Positive Transmuter returns → vault share price rises
- Negative Transmuter returns → vault share price falls
```

#### Fee Distribution Flow
```solidity
test_feeDist_90_10_split()
- Deposit: vault borrows USDC, creates 2x position
- Trading: Uniswap V3 accumulates fees on position
- Rebalance: collects all fees, splits 10/90
- Verify: Arcanum receives 10%, Transmuter receives 90%
- Compound: 90% re-added to positions in next deployment
```

#### Rebalancing Mechanics
```solidity
test_passiveRebalance_withFees()
- Passive: withdraws all positions, collects + compounds fees, redeploys at current price
  - No swaps, zero IL crystallization, ~$0.50 gas on L2

test_activeRebalance_baseLiquidityIncreases()
- Active (two-pass): collapse all → deploy wide+base+swap residual → TWAP check
  → pull back wide+base → redeploy all three tiers with balanced reserves
  - Swap via whitelisted aggregator; TWAP verified before and after
  - Base liquidity increases, limit shrinks (imbalance corrected)
```

#### Collateral Ratio Safety
```solidity
test_collateralRatio_boundaries()
- Entry CR: 200% (1 USDC debt = $2 collateral)
- +20% price move → CR ~227% (very safe)
- -20% price move → CR ~173% (still safe)
- -40% price move → CR ~140% (warning, near 130% liquidation threshold)
```

#### Multi-User Withdrawal Ordering
```solidity
test_multipleDepositors_fairWithdrawal()
- User A deposits 1 WETH (enters at 1:1 share ratio)
- Transmuter earns 10% fees → share price rises to 1.1
- User B deposits 1 WETH (enters at lower share ratio)
- User A withdraws first (receives more value due to early entry)
- User B's position protected, no dilution from new deposits
```

### Verified Protocol Properties

- **Fee Distribution**: Arcanum consistently receives 10% of both WETH and USDC fees
- **Capital Utilization**: >90% of vault capital deployed in Uniswap positions
- **Leverage Ratio**: Maintains ~200% CR at entry, scales with market price
- **CR Management**: `addCollateral` pushes CR above 200% (no borrowing); `repayDebt` further increases CR; both verified with formula checks
- **Oracle Independence**: Pool price manipulation does not affect CR calculations
- **Fairness**: Early depositors outperform later depositors (share price compounds)
- **Position Accuracy**: Wide/Base/Limit allocations match expected ratios
- **Reentrancy Safety**: All state updates before external calls
- **Sandwich Resistance**: Rebalancing via limit orders, not user-initiated swaps
- **Price Resilience**: Fees cushion losses during ETH price drops; protocol remains solvent under stress

---

## Fee Mechanics

### Fee Accrual

Fees accumulate in Uniswap V3 positions during trading:
- WETH/USDC 0.05% fee tier means traders pay 0.05% on each swap
- Liquidity providers (Transmuter positions) collect proportional fees based on % of liquidity
- Fees are **unclaimed** until explicitly collected during rebalance
- `getTotalAmounts()` discounts unclaimed fees by the CDP fee share (e.g. counts only 90% when `cdpFeeShare` = 10%), so share prices reflect the true LP-redeemable value rather than the gross fee amount

### Fee Collection Flow

```
1. Rebalance triggered (manual call by keeper/owner)
2. Remove all three positions (Wide, Base, Limit)
3. Collect all accumulated fees from Uniswap
4. Fee distribution (both tokens):
   - WETH fees: 10% transferred to Arcanum, 90% compounded
   - USDC fees: 10% transferred to Arcanum, 90% compounded
   - notifyFees(stableFees, volatileFees) updates dual accumulators
5. Re-place all positions at current tick with combined balances
```

### Fee Compounding Math

Example: 1 WETH deposited

```
T=0 Entry:
- Vault deposits: 1 WETH + 1 USDC (at ~2170 USDC/WETH, borrows from Arcanum)
- Transmuter mints: 1 LP token
- User receives: 1 vault share

T=7 days, $10,000 trading volume:
- Fees earned: ~$5 (0.05% of volume, split across WETH + USDC)
- Both token fees: 90% compounded, 10% to Arcanum suppliers
- Suppliers earn both WETH and USDC proportionally
- New LP tokens minted: 1.0015 (slightly more due to compounding)
- New vault share price: 1.0015 (value per share increased)

T=30 days:
- Cumulative fees: ~$20
- Fee split: $18 to Transmuter, $2 to Arcanum (in both tokens)
- Share price: 1.006+ (compounding accelerates growth)
```

### APY Calculation

For stablecoin suppliers in Arcanum (earning both tokens):

```
USDC APY = (USDC Fees × 10% / Total Supplied USDC) × (365 / days_elapsed)
WETH APY = (WETH Fees × 10% × ETH Price / Total Supplied USDC) × (365 / days_elapsed)
Total APY = USDC APY + WETH APY

Example:
- Total USDC fees collected: $10,000 → Arcanum: $1,000
- Total WETH fees collected: 0.5 ETH ($1,085) → Arcanum: $108.50
- Total USDC supplied: $100,000
- Days elapsed: 30
- USDC APY = ($1,000 / $100,000) × (365 / 30) = 12.17%
- WETH APY = ($108.50 / $100,000) × (365 / 30) = 1.32%
- Total APY = 13.49%
```

Suppliers can claim their proportional fee share (both USDC and WETH) anytime via `claimFees()`.

---

## Technical Details

### Decimal Handling

All contracts use **18-decimal WAD (wei-adjusted decimal)** internally:

| Token | Native Decimals | After Scaling | Operations |
|-------|-----------------|----------------|-----------|
| WETH | 18 | 1:1 (already WAD) | No scaling needed |
| USDC | 6 | × 10^12 to reach 18 | Scaled on input, descaled on output |

Example math:
```solidity
// Input: 1,000,000 USDC (6 decimals)
uint256 wad = AzothMath.scaleToWad(1000000, 6);  // = 1e18
// Calculation: wad = 1e18

// Output: convert back to USDC decimals
uint256 usdcAmount = AzothMath.scaleFromWad(wad, 6);  // = 1000000
```

### Position Deployment

Positions are deployed at **current price ± ticks**:

```solidity
uint24 tickSpacing = 100;  // 0.05% pool default

// Wide position: ±70% around current price
int24 wideLower = currentTick - (3500 * tickSpacing);  // ~70% below
int24 wideUpper = currentTick + (3500 * tickSpacing);  // ~70% above

// Base position: ±25% around current price
int24 baseLower = currentTick - (1250 * tickSpacing);  // ~25% below
int24 baseUpper = currentTick + (1250 * tickSpacing);  // ~25% above

// Limit order: ±10% around current price
int24 limitLower = currentTick - (500 * tickSpacing);  // ~10% below
int24 limitUpper = currentTick + (500 * tickSpacing);  // ~10% above
```

### TWAP Validation

Before any position change (rebalance, deposit, or withdraw), the TWAP is validated:

```solidity
int56 currentTick = getSpotTick(pool);
int56 twapTick = getTWAPTick(pool, 10 minutes);

if (Math.abs(currentTick - twapTick) > 500 ticks) {
    revert OracleDeviation();  // >5% price movement in 10 min
}
```

This prevents:
- Single-block flashloan price spoofing
- Sandwich attacks during rebalancing
- Oracle manipulation from reverting rebalance

### Liquidity Amounts

Deployed liquidity calculated via Uniswap V3 formulas:

```solidity
// For given tick range and amounts:
uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
    currentSqrtPrice,
    tickToSqrtPrice(lowerTick),
    tickToSqrtPrice(upperTick),
    wethAmount,
    usdcAmount
);

// Returned liquidity is the "L" value in pool accounting
// Used to claim fees and calculate user share
```

---

## Smart Contract Interactions

### Deposit Flow

```
User → Athanor.deposit(wethAmount)
  ├─ Transfer WETH from user to vault (via ERC-20 safe transfer)
  ├─ Athanor → Arcanum.borrow(usdcAmount)
  │   └─ Return USDC to vault
  ├─ Athanor → Transmuter.deposit(wethAmount, usdcAmount, min0, min1)
  │   ├─ TWAP check (revert if price manipulated)
  │   ├─ Remove ALL existing liquidity (passive rebalance)
  │   ├─ Collect fees, send 10% USDC to Arcanum + notifyFees()
  │   ├─ Pull new tokens from vault
  │   ├─ Re-place all positions at current tick with combined balance
  │   ├─ Mint Transmuter LP tokens
  │   └─ Return LP token amount
  ├─ Athanor → Arcanum.postCollateral(lpTokens)
  │   └─ Post Transmuter LP tokens as debt collateral
  └─ Mint vault shares to user
```

### Withdrawal Flow (Standard)

```
User → Athanor.withdraw(shares) or redeem(shares)
  ├─ Burn user's vault shares
  ├─ Calculate proportional Transmuter LP tokens to remove
  ├─ Athanor → Arcanum.withdrawCollateral(lpTokens)
  ├─ Athanor → Transmuter.withdraw(lpTokens, min0, min1)
  │   ├─ TWAP check (revert if price manipulated)
  │   ├─ Remove ALL liquidity from pool (passive rebalance)
  │   ├─ Collect fees, send 10% USDC to Arcanum + notifyFees()
  │   ├─ Send user's proportional share
  │   └─ Re-place remaining liquidity at current tick
  ├─ Athanor → Arcanum.repay(usdcDebtAmount)
  │   └─ Pay back borrowed USDC
  └─ Transfer WETH + leftover USDC to user
```

### Withdrawal Flow (Single-Asset via DEX Aggregator)

```
User → Athanor.withdrawWithSwap(shares, slippageBps, swapper, debtCoverPayload, residualSwapPayload, receiver)
  ├─ Validate: swapper is whitelisted, slippage ≤ 10%
  ├─ Burn shares, unwind Transmuter position (with slippage protection)
  ├─ Repay debt with available stables
  ├─ If stables short:
  │   ├─ Approve volatile to whitelisted swapper (oracle max + slippage)
  │   ├─ Execute swapper.call(debtCoverPayload) — WETH→USDC
  │   ├─ Validate: stables received ≥ debt, volatile spent ≤ max
  │   ├─ Clear allowance
  │   └─ Repay remaining debt
  ├─ If leftover stables:
  │   ├─ Approve stables to swapper
  │   ├─ Execute swapper.call(residualSwapPayload) — USDC→WETH
  │   ├─ Validate: volatile received ≥ oracle minimum
  │   └─ Clear allowance
  └─ Transfer only WETH to receiver
```

### Rebalance Flow

```
Keeper → Transmuter.rebalancePassive() OR rebalanceActive()
  ├─ Fetch current pool price/tick
  ├─ Transmuter → Pythia.validatePrice()
  │   ├─ Check TWAP vs spot
  │   └─ Revert if deviation >5%
  ├─ For each position:
  │   ├─ Burn liquidity (remove from pool)
  │   ├─ Collect fees
  │   └─ Receive WETH + USDC + fees
  ├─ Calculate 10/90 fee split on both WETH and USDC fees
  ├─ Transmuter → Arcanum: safeTransfer(10% WETH + 10% USDC) + notifyFees(stableFees, volatileFees)
  ├─ Redeploy remaining tokens across positions
  └─ Update position state and timestamp
```

---

## Build

```bash
forge install    # Install dependencies
forge build      # Compile
forge fmt        # Format
```

## Dependencies

| Package | Version | Purpose |
|---------|---------|---------|
| OpenZeppelin Contracts | 5.6.1 | ERC-20, SafeERC20, Math, ReentrancyGuardTransient |
| OpenZeppelin Upgradeable | 5.6.1 | UUPS, ERC20Upgradeable, OwnableUpgradeable |
| Uniswap V3 Core | - | Pool interface, TickMath, callbacks |
| Uniswap V3 Periphery | - | LiquidityAmounts, PositionKey |
| Forge Std | 1.15.0 | Test framework |

---

## Security

### Attack Vectors Mitigated

| Attack | Mitigation | Code |
|--------|-----------|------|
| **Flashloan Oracle Manipulation** | TWAP validation on all position changes (rebalance, deposit, withdraw) | `Transmuter._checkTwap()` |
| **Reentrancy** | ReentrancyGuardTransient (EIP-1153 transient storage) on all state-changing functions | `@OpenZeppelin ReentrancyGuardTransient` |
| **Donation Attack** | Minimum liquidity lock (1000 LP tokens to address(0xdead)) | `Transmuter.deposit()` |
| **Pool Price Manipulation** | Chainlink feeds used for CR valuation, not pool price | `Pythia.getPrice()` |
| **Sandwich During Rebalance** | Limit orders used for rebalancing, no user-initiated swaps | `Transmuter.rebalance()` |
| **Unauthorized Deposits** | Transmuter deposit only callable by authorized Athanor | `onlyVault` modifier |
| **Unauthorized Rebalance** | Rebalance only callable by keeper or owner | `onlyKeeper` modifier |
| **Malicious Swap Router** | Owner-whitelisted swapper addresses only | `Athanor.allowedSwappers` |
| **Swap Output Manipulation** | Oracle-enforced minimum outputs + balance snapshots | `Athanor.withdrawWithSwap()` |
| **Allowance Exploit** | Allowance set to 0 after every external swap call | `forceApprove(swapper, 0)` |
| **Swapper targeting protocol** | Swapper cannot be vault, Transmuter, or Arcanum address | `withdrawWithSwap()` validation |
| **Fee accumulator manipulation** | `notifyFees()` restricted to ALM token only + `nonReentrant` | `Arcanum.notifyFees()` |
| **Fee arithmetic underflow** | Rearranged arithmetic: `balance + totalBorrowed - totalSupplied` avoids intermediate underflow | `Arcanum._claimFees()` |
| **Dust debt accumulation** | Auto-repay uncollateralized dust debt from idle stables during CR enforcement | `Athanor._enforceHealthyCR()` |
| **Liquidation deadlock** | Partial liquidations accepted if CR improves, preventing deadlock on deeply underwater positions | `Arcanum.liquidate()` |
| **Vault↔ALM slippage** | Oracle-based minimum amounts on ALM deposit/withdraw calls | `Athanor._deposit()`, `Athanor._withdraw()` |
| **Router fund loss** | Delta-based refunds and excess return on all router operations | `Quintessence.repayDebt()`, `addCollateral()` |
| **Stuck tokens** | `sweepToken()` for recovering non-protocol tokens (blocks stable, volatile, ALM) | `Arcanum.sweepToken()` |
| **Swap payload reuse** | Separate payloads for each swap direction in `withdrawWithSwap` | `debtCoverPayload` + `residualSwapPayload` |
| **Precision loss** | `FullMath.mulDiv` and `Math.mulDiv` for overflow-safe single-step division | `TransmuterLib`, `ArcanumLib` |
| **Ownership transfer safety** | Two-step ownership transfer with `OwnershipTransferStarted` event for off-chain monitoring | `Transmuter.transferOwnership()` |

### Contract Patterns

**UUPS Upgradeable Pattern:**
- All contracts inherit `UUPSUpgradeable`
- Constructor calls `_disableInitializers()` to prevent direct initialization
- Initialization via `initialize()` function (called by proxy)
- Upgrade logic protected by `_authorizeUpgrade()` override (owner-only)

**Custom Errors:**
```solidity
error InsufficientDeposit();
error Unauthorized();
error PriceDeviation();
// vs require("string") - saves ~600 bytes per error
```

**Function Access Control:**
```solidity
modifier onlyVault() { require(msg.sender == address(vault)); _; }       // ALM deposit/withdraw
modifier onlyKeeper() { require(msg.sender == keeper); _; }              // rebalance
modifier nonReentrant() { /* OpenZeppelin transient storage pattern */ }  // all state-changing fns
// notifyFees(): restricted to almToken address
// sweepToken(): restricted to owner, cannot sweep stableAsset, volatileAsset, or almToken
```

### Assumptions & Limitations

1. **Arbitrum Mainnet Only**: Designed for Arbitrum; other chains need oracle/pool adjustments
2. **Fixed 2x Leverage**: Cannot adjust post-deployment without major refactoring
3. **No Liquidation Bots**: Users manually manage CR; must monitor position safety
4. **Manual Rebalancing**: Requires keeper/owner to call `rebalance()` (can be automated via Gelato)
5. **WETH/USDC 0.05% Pool Only**: Other pools/tiers require position tick recalibration
6. **No Flash Loans on Vault**: Vault cannot withdraw and redeploy in same block

---

## Deployment

### Prerequisites

```bash
# Install Foundry
curl -L https://foundry.paradigm.xyz | bash
foundryup

# Verify installation
forge --version
cast --version
```

### Environment Setup

```bash
# Create .env file
cat > .env << EOF
ARB_RPC_URL=https://arb-mainnet.g.alchemy.com/v2/YOUR_API_KEY
FORK_BLOCK_NUMBER=445441371
OWNER_PKEY=your_deployer_private_key_here
ARBISCAN_API_KEY=your_arbiscan_api_key_here
EOF

# Verify RPC works
cast chain-id --rpc-url $ARB_RPC_URL
```

### Build & Test

```bash
# Install dependencies
forge install

# Compile contracts
forge build

# Run full test suite
source .env && forge test -vv

# Check gas usage
source .env && forge test --gas-report
```

### Deploy (Full Protocol)

Deploys all contracts (Pythia, Transmuter, Arcanum, Athanor, Quintessence, AzothLens), wires them together, and registers pool 0.

```bash
source .env

# Dry run (simulation only — no on-chain tx):
forge script script/Deploy.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY

# Broadcast + verify on Arbiscan:
forge script script/Deploy.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
    --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
```

### Post-Deployment

1. **Verify Oracle Feeds**: Confirm Chainlink feed addresses are correct for Arbitrum
2. **Initialize Proxy**: Call `initialize()` on each proxy to set initial owner/keeper
3. **Test on Testnet First**: Deploy on Arbitrum Goerli before mainnet
4. **Whitelist Borrower**: Add Athanor address to Arcanum authorized borrowers
5. **Set Volatile Asset**: Call `cdp.setVolatileAsset(WETH)` to enable dual-token fee distribution
6. **Configure Keeper**: Set keeper address for automated rebalancing
6. **Whitelist DEX Aggregators**: Add trusted swapper addresses for `withdrawWithSwap`:
   ```bash
   # Example: whitelist 1inch, 0x, and Odos on Arbitrum
   cast send $VAULT "setAllowedSwapper(address,bool)" 0x111111125421cA6dc452d289314280a0f8842A65 true  # 1inch V6
   cast send $VAULT "setAllowedSwapper(address,bool)" 0xDef1C0ded9bec7F1a1670819833240f027b25EfF true  # 0x Exchange Proxy
   cast send $VAULT "setAllowedSwapper(address,bool)" 0xa669e7A0d4b3e4Fa48af2dE86BD4CD7126Be4e13 true  # Odos V2
   ```

---

## Gas Optimization

### Compilation Settings

```toml
[profile.default]
solc_version = "0.8.26"
optimizer = true
optimizer_runs = 200          # Balance between size and execution cost
evm_version = "cancun"        # Latest EVM opcodes
via_ir = true                 # IR compilation reduces bytecode ~15%
```

### Operation Gas Costs (Arbitrum L2)

| Operation | Gas | Cost ($) | Notes |
|-----------|-----|----------|-------|
| First Deposit | 820,000 | ~$0.08 | Position deployment, Arcanum setup |
| Subsequent Deposit | 750,000 | ~$0.07 | Same positions, liquidity add only |
| Withdraw | 680,000 | ~$0.07 | Remove liquidity, repay debt |
| Passive Rebalance | 500,000 | ~$0.05 | Limit order removal/redeploy only |
| Active Rebalance | 1,200,000 | ~$0.12 | Full position redeploy with swap |
| Arcanum Supply | 95,000 | ~$0.01 | Simple USDC deposit |
| Arcanum Borrow | 300,000 | ~$0.03 | Collateral validation included |

### Optimization Techniques

1. **Via IR Compilation**: Reduces bytecode size by ~15% through intermediate representation
2. **Batch Operations**: Fee collection + redeployment in single call (vs separate transactions)
3. **Custom Errors**: Save ~600 bytes per error vs `require("string")`
4. **Strategic Storage**: Pack related variables (active bools, small uints) in same slot
5. **Lazy Initialization**: Pools/positions only created on first deposit
6. **Multicall Batching**: Uniswap V3 calls batched where possible

---

## Monitoring & Maintenance

### Key Metrics to Monitor

1. **Collateral Ratio**: Target 200%, warn below 150%
2. **Fee Accrual**: Expected daily fees = (tvl × fee_tier × volume_ratio)
3. **Share Price Growth**: Should correlate with fee accrual + market movement
4. **Position Ranges**: Verify Wide/Base in range, Limit single-sided
5. **Rebalance Frequency**: Passive ~weekly, active ~never (emergency only)

### Rebalancing Schedule

```bash
# Manual rebalancing (daily recommended)
cast send $TRANSMUTER_ADDRESS "rebalancePassive()" --rpc-url $ARB_RPC_URL --private-key $PRIVATE_KEY

# Or use automation service:
# - Gelato: Automated execution on time/block interval
# - Chainlink Keepers: Upkeep-based automation
# - Custom bot: Monitor CR, call rebalance when needed
```

### Upgrade Path

When changes needed:

1. **Bug Fix**: Create new implementation contract, call `upgradeTo(newImpl)`
2. **Parameter Change**: New implementation with modified constants, upgrade via proxy
3. **Feature Addition**: Extended implementation maintaining storage layout
4. **Data Migration**: Careful planning required to preserve state during upgrade

---

## Future Enhancements

- **Multi-Pool Support**: Extend to other Uniswap V3 pools (USDC/USDT, ETH/ARB)
- **Dynamic Leverage**: Allow users to select 1.5x/2x/3x/5x leverage
- **DAO Governance**: Transition parameters to DAO control
- **Automated Keepers**: Integrate Gelato/Chainlink for autonomous rebalancing
- **Insurance Pool**: Protocol insurance for black swan events
- **Staking/Points**: Reward long-term depositors with points/NFTs

---

## References

- [ERC-4626 Tokenized Vault Standard](https://eips.ethereum.org/EIPS/eip-4626)
- [Uniswap V3 Documentation](https://docs.uniswap.org/concepts/protocol/concentrated-liquidity)
- [OpenZeppelin Upgradeable Contracts](https://docs.openzeppelin.com/contracts/4.x/upgradeable)
- [UUPS Proxy Pattern](https://docs.openzeppelin.com/contracts/4.x/api/proxy#UUPSUpgradeable)
- [Chainlink Data Feeds](https://docs.chain.link/data-feeds/price-feeds)

---

## License

MIT

## Support & Feedback

- **Issues**: Open a GitHub issue for bugs or feature requests
- **Security**: For security vulnerabilities, contact security@azoth.finance
- **Documentation**: Full API docs available at [docs.azoth.finance](https://docs.azoth.finance)
