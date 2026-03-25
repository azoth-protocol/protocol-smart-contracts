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
               │     AZOTH VAULT (ERC-20)       │
               │  1. Borrows $2,170 USDC from   │
               │     CDP                        │
               │  2. Deposits WETH + USDC into  │
               │     ALM                        │
               │  3. Posts ALM LP tokens as     │
               │     collateral to CDP          │
               └──────────┬───────────┬─────────┘
                          │           │
                ┌─────────▼──┐   ┌────▼──────────┐
                │ AZOTH ALM  │   │  AZOTH CDP    │
                │ (ERC-20 LP)│   │ (Lending Pool)│
                │            │   │               │
                │ WIDE  10%  │   │ Collateral:   │
                │ BASE  90%  │   │  ALM tokens   │
                │ LIMIT rest │   │ Debt: USDC    │
                └─────┬──────┘   └───────┬───────┘
                      │                  │
                      └───── Fees ───────┘
                        10% -> CDP suppliers
                        90% -> compounded in ALM
```

| Contract | Role | Standard |
|----------|------|----------|
| **AzothVault** | User-facing entry point. Single-asset deposit, orchestrates leverage | ERC-20, UUPS |
| **AzothALM** | Automated Liquidity Manager. 3-position Uniswap V3 strategy | ERC-20 LP, UUPS |
| **AzothCDP** | Lending pool. Stablecoin suppliers earn yield, vault borrows | UUPS |
| **AzothOracle** | Chainlink wrapper. Normalizes prices to 18-decimal WAD | UUPS |

---

## How It Works

### Deposit

1. User deposits WETH into `AzothVault`
2. Vault borrows equivalent USDC from `AzothCDP`
3. Vault deposits both tokens into `AzothALM`, gets LP tokens
4. LP tokens posted as collateral in CDP
5. User receives vault shares (equity = collateral - debt)

**Result:** 2x leveraged LP. Full WETH exposure preserved.

### Fee Accrual

The ALM earns Uniswap V3 trading fees on the full leveraged capital. During each rebalance:
- **90%** of fees are compounded back into positions
- **10%** sent directly to the CDP for stablecoin suppliers

No protocol fees. No hidden charges.

### Withdrawal

1. Burns user's vault shares
2. Withdraws proportional ALM collateral from CDP
3. Redeems ALM LP tokens for WETH + USDC
4. Repays proportional USDC debt
5. Returns remaining tokens to user

### CR Management

Users maintain their collateral ratio with two functions:

| Function | Effect |
|----------|--------|
| `addCollateral(wethAmount)` | Deposits extra WETH, increases collateral |
| `repayDebt(usdcAmount)` | Pays down USDC debt directly |

---

## ALM: Three-Position Strategy

Capital is deployed across three concurrent Uniswap V3 positions:

| Position | Allocation | Range | Purpose |
|----------|-----------|-------|---------|
| **Wide** | 10% | ~5300 ticks | Safety net. Always in range during large moves |
| **Base** | 90% | ~2230 ticks | Primary fee earner. Concentrated for max capture |
| **Limit** | Excess | ~490 ticks | Single-sided. Converts leftover tokens passively |

### Rebalancing

**Passive** (every 1-4 hours):
- Withdraws all, collects fees, splits 10/90, redeploys at current price
- No swaps. Zero IL crystallization. Gas only (~$0.50 on L2)

**Active** (emergency):
- Triggered when positions go significantly out of range
- Includes external swap to restore balance
- TWAP check before and after prevents manipulation

### TWAP Protection

Every rebalance verifies: `|spotTick - twapTick| <= 500 ticks` (10-minute TWAP). Prevents sandwich attacks during rebalancing.

---

## CDP: Lending Pool

**Supply side:** Stablecoin holders deposit USDC and earn yield from 10% of protocol trading fees.

**Borrow side:** Only authorized borrowers (AzothVault) can borrow against ALM LP collateral.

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

| Contract | Address |
|----------|---------|
| Uniswap V3 Pool (WETH/USDC 0.05%) | `0xC6962004f452bE9203591991D15f6b388e09E8D0` |
| WETH (token0) | `0x82aF49447D8a07e3bd95BD0d56f35241523fBab1` |
| USDC (token1) | `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` |

---

## Project Structure

```
src/
├── AzothVault.sol              User-facing deposit vault
├── AzothALM.sol                Automated Liquidity Manager
├── AzothCDP.sol                Collateralized Debt Position
├── AzothOracle.sol             Chainlink oracle wrapper
├── interfaces/
│   ├── IAzothVault.sol
│   ├── IAzothALM.sol
│   ├── IAzothCDP.sol
│   └── IAzothOracle.sol
└── libraries/
    ├── AzothErrors.sol         Shared custom errors
    └── AzothMath.sol           Math utilities

test/
├── helpers/
│   ├── BaseTest.sol            Deploys full stack on Arbitrum fork
│   └── SwapHelper.sol          Generates real trading volume
├── AzothALM.t.sol              ALM unit tests
├── AzothCDP.t.sol              CDP unit tests
├── AzothVault.t.sol            Vault unit tests
├── AzothOracle.t.sol           Oracle unit tests
├── Integration.t.sol           Full lifecycle (11 phases)
├── FeeFlow.t.sol               Fee generation and 10/90 split
├── ALMExhaustive.t.sol         Share price, dilution, positions
├── VaultExhaustive.t.sol       Leverage, multi-user, CR management
├── CDPExhaustive.t.sol         Liquidation, supplier accounting
├── Security.t.sol              TWAP, oracle, access control, attacks
└── RealWorldSimulation.t.sol   14 real-world market simulations
```

---

## Testing

All 96 tests run against an **Arbitrum mainnet fork** pinned at block `445441371`.

```bash
# Run all tests
forge test

# With verbose output
forge test -vv

# Specific suite
forge test --match-contract RealWorldSimulationTest -vv

# Single test with full trace
forge test --match-test test_feeSplit_10_90_accuracy -vvvv
```

### 96 Tests Across 11 Suites

| Suite | Tests | Coverage |
|-------|-------|----------|
| AzothALM | 7 | Deposit, withdraw, rebalance, positions |
| AzothCDP | 6 | Supply, borrow, repay, collateral |
| AzothVault | 7 | Deposit, withdraw, CR management |
| AzothOracle | 5 | Price feeds, staleness, decimals |
| Integration | 1 | Full 11-phase lifecycle |
| FeeFlow | 5 | Fee generation, split verification, compounding |
| ALMExhaustive | 10 | Share price integrity, no dilution, edge cases |
| VaultExhaustive | 10 | Leverage ratio, multi-user ordering, partial withdrawals |
| CDPExhaustive | 9 | Liquidation, CR boundaries, supplier accounting |
| Security | 17 | TWAP, oracle independence, access control, donation attacks |
| RealWorldSimulation | 14 | Trading volume, APY calc, protocol growth, stress tests |

### Verified Properties

- Fee split: CDP receives ~10% of total fees
- Capital utilization: >99.99% deployed in positions
- Leverage: ~200% CR at entry (2x)
- Oracle: Pool manipulation does not affect CR
- Fairness: Early depositors earn more, no dilution on new deposits
- Positions: Wide > Base > Limit, limit is single-sided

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
| OpenZeppelin Contracts | 5.6.1 | ERC-20, SafeERC20, Math, ReentrancyGuard |
| OpenZeppelin Upgradeable | 5.6.1 | UUPS, ERC20Upgradeable, OwnableUpgradeable |
| Uniswap V3 Core | - | Pool interface, TickMath, callbacks |
| Uniswap V3 Periphery | - | LiquidityAmounts, PositionKey |
| Forge Std | 1.15.0 | Test framework |

---

## Security

- **UUPS upgradeable** with `_disableInitializers()` in all constructors
- **Custom errors** via shared `AzothErrors` library (gas-efficient)
- **Reentrancy guards** on all state-changing functions
- **TWAP check** prevents rebalancing during price manipulation
- **Chainlink oracle** for collateral valuation (pool-price independent)
- **Minimum liquidity lock** (1000 shares to `0xdead`) prevents inflation attacks
- **Authorized borrowers** whitelist for CDP access
- **Slippage protection** on ALM deposits and withdrawals

---

## License

MIT
