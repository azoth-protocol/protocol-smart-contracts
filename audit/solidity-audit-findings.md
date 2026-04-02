# Security Review — Azoth Protocol

## Scope

|                                  |                                                        |
| -------------------------------- | ------------------------------------------------------ |
| **Mode**                         | ALL / default                                          |
| **Files reviewed**               | `AzothALM.sol` . `EngineViewer.sol` . `EngineCore.sol` . `EngineRanges.sol` . `EngineRebalancer.sol` . `AzothHub.sol` . `HubViewer.sol` . `HubActions.sol` . `AzothCDP.sol` . `LendingViewer.sol` . `LendingAccounting.sol` . `LendingCore.sol` . `AzothConfig.sol` . `PriceFetcher.sol` . `TokenMath.sol` . `UniV3Math.sol` . `AzothLens.sol` |
| **Confidence threshold (1-100)** | 80                                                     |

---

## Findings

### [92] 1. Token0/Token1 ordering assumption in AzothALM may swap volatile/stable, causing deposits to lose value

`AzothConfig.registerPool` . Confidence: 92

**Description:**
`AzothConfig.registerPool` assigns `token0` as `volatile` and `token1` as `stable`. However, Uniswap V3 sorts tokens by address (`token0 < token1`), so which token is token0 depends on addresses, not economic role. If the stable token has a lower address than the volatile token, `tokenA` (treated as volatile in `AzothALM`) would actually be the stable token. The `uniswapV3MintCallback` sends `owed0` from `tokenA` and `owed1` from `tokenB`, which matches the Uniswap pool's expectation only if tokenA=token0 and tokenB=token1.

**Fix:** Accept `volatile` and `stable` addresses as parameters to `registerPool` and verify they match `token0`/`token1` in either order.

**Status:** FIXED

---

### [90] 2. First-deposit share inflation via direct token transfer before `addLiquidity`

`AzothALM.addLiquidity` . Confidence: 90

**Description:**
On first deposit, `minted = max(usedA, usedB)` and `SEED_LOCK = 1e6` is burned to dead address. An attacker can: (1) be the first depositor with dust amounts, receiving 1 share; (2) directly transfer large amounts of tokens to the ALM contract. The `SEED_LOCK` of 1e6 is too small when the stable token has 6 decimals (USDC) — 1e6 = $1 of locked value is trivially cheap.

**Fix:** Increase `SEED_LOCK` to `1e15`.

**Status:** FIXED

---

### [88] 3. Hub liquidate() almHeld underflow blocks liquidations

`HubActions.liquidate` . Confidence: 88

**Description:**
`stake.almHeld -= almTaken` can underflow if CDP state diverges from Hub state (e.g. `boostCollateral` called directly on CDP). This makes liquidation revert, blocking the protocol's safety mechanism.

**Fix:** Use saturating subtraction: `stake.almHeld = almTaken > stake.almHeld ? 0 : stake.almHeld - almTaken;`

**Status:** FIXED

---

### [87] 4. Non-upgradeable ReentrancyGuard with UUPS proxy

`AzothALM.constructor` . Confidence: 87

**Description:**
`AzothALM`, `AzothCDP`, and `AzothHub` inherit non-upgradeable `ReentrancyGuard` alongside UUPS proxy pattern. The constructor runs on the implementation context, not the proxy. The proxy's storage has uninitialized reentrancy guard state.

**Fix:** Switch all three contracts to `ReentrancyGuardUpgradeable` and call `__ReentrancyGuard_init()` in initialize.

**Status:** FIXED

---

### [85] 5. AzothCDP ERC4626 withdraw can be blocked when poolAvailable is insufficient due to high utilization

`AzothCDP._withdraw` . Confidence: 85

**Description:**
The `_withdraw` override requires `poolAvailable >= assets`. When utilization is high (90%), suppliers cannot withdraw. No interest rate model incentivizes repayment.

**Status:** ACKNOWLEDGED — Architectural design choice. Requires interest rate model or withdrawal queue (future work).

---

### [85] 6. Bad debt socialization silently reduces poolDeposits, causing ERC4626 share value loss

`LendingCore.seize` . Confidence: 85

**Description:**
When collateral is exhausted, bad debt handling reduces `poolDeposits` without burning shares, silently diluting suppliers.

**Fix:** Absorb bad debt from `earnedFeesStable` first before reducing `poolDeposits`.

**Status:** FIXED

---

### [83] 7. HubActions.reduce() uses stale almHeld for proportional debt calculation, enabling debt evasion

`HubActions.reduce` . Confidence: 83

**Description:**
If a user calls `topUp` to inflate `almHeld`, then `reduce` with the original amount, `debtPortion` will be smaller (larger denominator). This allows extracting collateral while minimizing debt repayment.

**Fix:** Save original debt/ALM ratio before reduce, verify it doesn't worsen after.

**Status:** FIXED

---

### [82] 8. PriceFetcher.readUSD assumes feed decimals are less than 18

`PriceFetcher.readUSD` . Confidence: 82

**Description:**
`18 - feedDecimals` underflows in Solidity 0.8+ if feedDecimals > 18.

**Fix:** Add if/else for feedDecimals > 18 case.

**Status:** FIXED

---

### [80] 9. Double transfer of stable tokens in LendingCore.seize — liquidator pays twice

`LendingCore.seize` / `HubActions.liquidate` . Confidence: 80

**Description:**
The Hub pulls `repayAmount` from liquidator, but for fee-on-transfer tokens, the actual received amount may be less than requested. When CDP then pulls from Hub, the amount may be insufficient.

**Fix:** Measure actual received after transfer, use that for CDP approval.

**Status:** FIXED

---

## Leads

- **Stale totalHoldings in addLiquidity during rebalance** — flash-loan sandwich could manipulate `sqrtPriceX96` during deposit (TWAP check only on rebalance)
- **HubState sync pattern may lose updates** — keccak256-slot storage with manual sync is fragile for future upgrades
- **CDPState sync may diverge from actual storage** — manual two-way sync between real storage and library storage
- **emergencyExitPool does not pause the contract** — users can still `addLiquidity` after emergency drain
- **LendingCore.openDebt division by zero** — if `poolDeposits` hits 0 via bad debt while `poolAvailable` > 0

---

> This review was performed by an AI assistant (Pashov Audit Group Skills). AI analysis cannot verify the complete absence of vulnerabilities. Team security reviews, bug bounty programs, and on-chain monitoring are strongly recommended.
