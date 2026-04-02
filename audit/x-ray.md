# X-Ray Report

> Azoth Protocol | 2100 nSLOC | cf20d6e (`develope`) | Foundry | 02/04/26

---

## 1. Protocol Overview

**What it does:** Azoth is a leveraged liquidity provisioning protocol that lets users deposit a volatile asset, borrow stablecoins against it, and deploy both into a managed Uniswap V3 ALM position -- earning LP fees on leveraged capital.

- **Users**: Depositors provide volatile tokens (e.g. WETH) to open leveraged LP positions; Lenders supply USDC to the CDP vault (ERC4626) and earn yield from borrower interest and LP fees.
- **Core flow**: User deposits volatile via Hub, Hub borrows equal-USD stable from CDP, both tokens go into ALM as Uniswap V3 LP, ALM tokens locked as collateral in CDP.
- **Key mechanism**: Three-range Uniswap V3 ALM (wide, base, limit) with keeper-driven rebalancing. CDP acts as both lending pool (ERC4626 for suppliers) and collateral/debt ledger for borrowers.
- **Token model**: ALM tokens are ERC20 LP shares representing proportional ownership of the Uniswap V3 positions. CDP vault shares are ERC4626 representing supplier deposits.
- **Admin model**: AzothConfig holds all protocol parameters, controlled by ADMIN_ROLE. Treasury address controls upgrades on ALM and CDP. Keepers are whitelisted addresses that execute rebalances and fee harvesting.

For a visual overview of the protocol's architecture, see the [architecture diagram](architecture.svg).

### Contracts in Scope

| Subsystem | Key Contracts | nSLOC | Role |
|-----------|--------------|------:|------|
| Engine (ALM) | AzothALM, EngineCore, EngineRanges, EngineRebalancer | ~750 | Manages Uniswap V3 positions across 3 ranges, handles deposits/withdrawals, rebalancing |
| Hub | AzothHub, HubActions | ~280 | User-facing coordinator: open/close/reduce leveraged positions, liquidations |
| Lending (CDP) | AzothCDP, LendingCore, LendingAccounting | ~350 | ERC4626 lending vault, debt/collateral ledger, liquidation logic |
| Config | AzothConfig | ~210 | Global parameter registry, pool registration, keeper/router whitelists |
| Libraries | PriceFetcher, TokenMath | ~60 | Chainlink oracle reads, decimal normalization |
| Periphery | AzothLens, EngineViewer, HubViewer, LendingViewer | ~450 | Read-only view contracts (mostly TODO stubs) |

### Backwards-Compatibility Code

- `EngineRebalancer.executeRebalance()` / `executeSwapRebalance()` -- library functions that revert with "NOT_IMPLEMENTED". The actual rebalance logic is implemented directly in AzothALM. The library struct `ALMState` is unused.
- `UniV3Math` -- all functions return 0 or revert with TODO. The actual Uniswap V3 math is in EngineRanges. This library appears to be a dead remnant.

### How It Fits Together

The core trick: Users get leveraged Uniswap V3 LP exposure by depositing volatile tokens; the protocol borrows matching stablecoins from an ERC4626 lending pool and deploys both into a keeper-managed ALM.

### Open Position (User via Hub)

```
User
 └─ AzothHub.open(poolId, volatileAmount, minALM)
    ├─ HubActions.open()
    │  ├─ IERC20.safeTransferFrom(user → Hub)     ← pull volatile
    │  ├─ PriceFetcher.readUSD()                   ← compute equal-value borrow
    │  ├─ AzothCDP.openDebt(user, stableAmount)    ← borrow USDC from lending pool
    │  ├─ AzothALM.addLiquidity(vol, stab)         ← deposit into Uniswap V3
    │  │  ├─ UniswapV3Pool.mint() × 3 ranges       ← wide, base, limit
    │  │  └─ _mint(recipient, shares)               ← ALM ERC20 tokens
    │  └─ AzothCDP.lockCollateral(user, almMinted)  ← lock ALM as collateral
    └─ Stake recorded in Hub storage
```
*Critical: borrow amount is oracle-derived; oracle manipulation directly affects leverage ratio.*

### Rebalance (Keeper)

```
Keeper
 └─ AzothALM.executeSwapRebalance(instruction)
    ├─ _validateRebalancePreconditions()
    │  ├─ cooldown check (lastRebalanceAt + cooldown)
    │  ├─ min tick movement check
    │  └─ TWAP deviation check
    ├─ _drainAll()                                  ← burn all 3 ranges, collect fees
    ├─ _splitFees(feesA, feesB)                     ← CDP + treasury + vault split
    ├─ _executeSwap(instruction)                    ← call whitelisted router
    │  └─ router.call(routerPayload)                ← arbitrary calldata
    ├─ _buildAndSetRanges(tick)                     ← compute new wide/base/limit
    ├─ _deployAll()                                 ← mint into 3 new ranges
    └─ _checkTwapDeviation()                        ← post-swap TWAP sanity check
```
*Critical: keeper provides router + calldata; whitelisting and slippage check are the only guards.*

### Liquidation (Anyone via Hub)

```
Liquidator
 └─ AzothHub.liquidate(poolId, user, repayAmount)
    ├─ HubActions.liquidate()
    │  ├─ IERC20.safeTransferFrom(liquidator → Hub) ← pull USDC
    │  ├─ AzothCDP.seize(user, repayAmount)
    │  │  ├─ LendingCore.seize()
    │  │  │  ├─ _computeALMPrice()                  ← oracle-based health check
    │  │  │  ├─ LendingAccounting.computeHealthFactor()
    │  │  │  ├─ require(hf < 1e18)                   ← must be underwater
    │  │  │  └─ compute almTaken with bonus
    │  │  └─ Transfer ALM to Hub
    │  └─ Transfer ALM to liquidator
    └─ Hub stake updated to reflect seizure
```
*Critical: ALM price depends on totalHoldings() which reads live Uniswap positions -- manipulable via pool state.*

---

## 2. Threat & Trust Model

### Protocol Threat Profile

> Protocol classified as: **Yield Aggregator / Vault** with **Lending/Borrowing** and **DEX/AMM** characteristics

The protocol combines ERC4626 vault mechanics (CDP as a lending pool), collateralized debt positions (borrow/repay/liquidate), and concentrated liquidity management on Uniswap V3. The ALM is functionally a managed vault over Uni V3 positions, while the CDP is a lending market where ALM tokens serve as collateral.

### Actors & Adversary Model

| Actor | Trust Level | Capabilities |
|-------|-------------|-------------|
| User | Untrusted | Open/close/reduce positions via Hub, deposit/withdraw from CDP vault, topUp collateral, payDown debt. All operations gated by whenNotPaused on open. |
| Lender (Supplier) | Untrusted | Deposit/withdraw USDC from ERC4626 CDP vault. Shares in CDP vault. |
| Liquidator | Untrusted | Repay portion of underwater user's debt and receive ALM tokens with bonus. Capped at maxLiquidationCloseBps of debt. |
| Keeper | Bounded (whitelisted by admin) | Execute rebalances (with swap instructions), harvest CDP fees. Not subject to whenNotPaused on rebalance. All rebalance functions are nonReentrant + onlyKeeper. |
| Admin (ADMIN_ROLE / Treasury) | Trusted | Set all protocol parameters instantly (no timelock), register pools, whitelist keepers/routers, set oracle feeds, set treasury address, upgrade ALM/CDP/Config contracts. No operational delay on any action. |
| Guardian | Bounded (Hub + Keeper + Treasury) | Can pause contracts and trigger emergency exit from pool positions. |

**Adversary Ranking** (ordered by threat level):

1. **Oracle manipulator** -- Chainlink feeds determine borrow amounts, health factors, and liquidation triggers. Stale or manipulated prices directly affect the solvency of every position.
2. **Compromised keeper** -- Keepers control rebalance logic including arbitrary router calldata execution. A compromised keeper can drain ALM funds through a malicious swap instruction.
3. **Compromised admin** -- Can change oracle feeds, liquidation thresholds, fee parameters, and upgrade any core contract instantly with no timelock or delay.
4. **Flash loan / MEV attacker** -- Can manipulate Uniswap V3 pool state to affect ALM share price calculations, potentially triggering unfair liquidations or extracting value during deposits/withdrawals.
5. **First depositor / share inflation attacker** -- ALM has SEED_LOCK protection (1e6 to dead address), but CDP vault relies on OZ ERC4626 defaults.

See [entry-points.md](entry-points.md) for the full permissionless entry point map.

### Trust Boundaries

1. **User <-> Hub**: Users interact through Hub which orchestrates multi-contract operations. The Hub is a trusted intermediary that holds transient token balances. If Hub is compromised (via upgrade), all user positions are at risk.
2. **Hub <-> CDP**: Hub is the sole entity authorized to open debt, lock/unlock collateral, and trigger seizure. The `onlyHub` modifier on CDP is the trust gate. Hub address is set by admin in AzothConfig with no delay.
3. **Hub <-> ALM**: Hub calls addLiquidity/removeLiquidity on ALM. ALM is permissionless for deposits (no `onlyHub`), meaning anyone can add liquidity directly -- but this is by design for composability.
4. **Keeper <-> ALM**: Keepers execute rebalances with arbitrary swap router calldata. Trust boundary: router must be whitelisted in config, and TWAP deviation + slippage checks bound the damage. However, these are admin-configurable parameters.
5. **Admin <-> Everything**: No timelock on any operational action. Admin can change oracle feeds, liquidation threshold, keeper whitelist, treasury address, and upgrade contracts. The only delay is on DEFAULT_ADMIN_ROLE transfer (OZ AccessControl standard, which has NO built-in delay -- this is NOT AccessControlDefaultAdminRules).

### Key Attack Surfaces

- **ALM share price manipulation via Uniswap pool state** -- `totalHoldings()` reads live Uniswap V3 position amounts via `slot0()`. An attacker who manipulates the pool price within a transaction can inflate/deflate the apparent ALM value. This affects: health factor calculations in CDP (liquidation triggers), the mint/burn ratio in addLiquidity/removeLiquidity, and the borrow amount in Hub.open(). TWAP checks exist for rebalance but NOT for user deposit/withdrawal or liquidation.

- **Keeper swap instruction trust** -- `executeSwapRebalance()` passes keeper-provided `routerPayload` to a whitelisted router via low-level `.call()`. The router whitelist is the only protection. A compromised keeper with a legitimate whitelisted router could construct calldata that routes funds to an attacker address (e.g., multi-hop swap through attacker-controlled pool). The `minReceived` slippage check limits but does not eliminate this risk.

- **Admin operational powers without timelock** -- All AzothConfig setters execute instantly. Admin can: change oracle feeds (`setPoolFeeds`) to attacker-controlled addresses, set liquidation threshold to 0 (force-liquidate everyone), set maxUtilization to 10000 (drain lending pool), change treasury to steal protocol fees, upgrade ALM/CDP to malicious implementations. No timelock, no multi-sig requirement enforced on-chain.

- **CDP vault share price during fee harvesting** -- `harvestFees()` only accounts for the stable portion (feeB) of CDP fees. Volatile fees (feeA) are received by the contract but not added to `totalAssets()`, creating a permanent accounting leak. Over time, volatile fees accumulate in the CDP contract without benefiting vault shareholders.

- **Liquidation health factor based on spot ALM price** -- `LendingCore.seize()` computes `_computeALMPrice()` using `engine.totalHoldings()` which reads live Uniswap state. An attacker could: manipulate pool price down -> trigger liquidation at deflated ALM price -> receive more ALM tokens per repaid USDC -> restore price -> profit from the bonus + price recovery.

- **First deposit on CDP vault (ERC4626)** -- The CDP uses standard OZ ERC4626 without virtual offset or minimum deposit. The AzothALM has a SEED_LOCK of 1e6 tokens to dead address, but the CDP has no equivalent protection against share inflation attacks on the lending pool side.

### Upgrade Architecture Concerns

- **AzothALM (UUPS)** -- Upgrade authorized by `msg.sender == config.treasury()`. No timelock. Implementation holds all LP state and token balances. Upgrade allows complete replacement of logic with access to all funds.
- **AzothCDP (UUPS)** -- Same upgrade pattern via treasury. ERC4626 vault with supplier deposits. Upgrade can alter share accounting logic.
- **AzothConfig (UUPS)** -- Upgrade authorized by UPGRADER_ROLE. Controls all protocol parameters. Upgrading config can alter the parameter getters that every other contract depends on.
- **AzothHub (UUPS)** -- Upgrade authorized by ADMIN_ROLE. Holds stake mappings. All three core contracts trust Hub address from config.
- **Storage gap adequacy** -- ALM has `uint256[25]`, CDP has `uint256[25]`, Hub has `uint256[30]`, Config has `uint256[35]`. These appear adequate for current storage layouts.
- **Implementation initialization** -- All four upgradeable contracts call `_disableInitializers()` in constructor, preventing initialization of implementation contracts.

### Protocol-Type Concerns

**As a Yield Aggregator / Vault:**
- ALM `removeLiquidity()` is NOT gated by `whenNotPaused` -- users can always withdraw. This is likely intentional but means that during an emergency, withdrawals can still drain the pool while the keeper cannot rebalance.
- Share price calculation in `addLiquidity()` uses `_totalHoldings()` which includes uncollected Uni V3 fees. Fee accrual is non-deterministic and depends on trading activity -- share price can jump when fees are collected during `_pokeAll()`.

**As a Lending/Borrowing protocol:**
- No interest rate model. Borrowers pay 0% interest. The CDP vault earns yield only from LP fee share (cdpFeeShareBps). If LP fees are low, suppliers earn nothing while their capital is at risk.
- Bad debt socialization in `LendingCore.seize()`: when collateral is exhausted, remaining debt is subtracted from `poolDeposits`, directly reducing the vault's asset base and all supplier share values.
- `openDebt()` requires `debts[user].owedStable == 0` -- users cannot increase their borrow. They must close and reopen, which costs gas and may result in different oracle prices.

### Temporal Risk Profile

**Deployment & Initialization:**
- All four core contracts use `initializer` modifier. The `initialize()` functions grant roles to `msg.sender`. If deployment and initialization are not atomic, an attacker could front-run initialization on any of the proxies.
- AzothConfig.initialize() sets `DEFAULT_ADMIN_ROLE` to the caller. If the admin forgets to transfer this role to a multisig, a single EOA controls all upgrades and parameter changes.

**Market Stress:**
- Chainlink staleness check is 86,400 seconds (24 hours). For volatile assets like ETH, a 24-hour stale price during a crash could leave the protocol operating on grossly incorrect prices. Typical ETH/USD heartbeat on Arbitrum is 3600s.
- No circuit breaker on liquidations. During a crash, cascading liquidations could drain the CDP pool's available liquidity, preventing suppliers from withdrawing.

### Composability & Dependency Risks

**Dependency Risk Map:**

> **Chainlink Price Feeds** -- via `PriceFetcher.readUSD(feed)`
> - Assumes: price > 0, updatedAt > 0, staleness < 86400s
> - Validates: answer > 0, staleness check
> - Mutability: Feed addresses changeable by admin via `setPoolFeeds()` (instant, no timelock)
> - On failure: revert (entire operation fails)

> **Uniswap V3 Pool** -- via `AzothALM` (mint, burn, collect, slot0, observe)
> - Assumes: pool state is accurate and not manipulated within the transaction
> - Validates: TWAP deviation check (rebalance only, not deposits/withdrawals)
> - Mutability: Immutable (set at pool registration)
> - On failure: revert

> **Whitelisted Swap Router** -- via `AzothALM._executeSwap()`
> - Assumes: router executes a valid token swap
> - Validates: balance delta >= minReceived, router is whitelisted
> - Mutability: Whitelist changeable by admin (instant)
> - On failure: revert ("SWAP_FAILED")

**Token Assumptions (unvalidated):**
- Stable token: hardcoded to 6 decimals in `AzothCDP.initialize()`. If a non-6-decimal stable is used, all lending math breaks.
- Fee-on-transfer tokens: No handling in any token transfer path. Using a fee-on-transfer token would break accounting throughout.
- Rebasing tokens: Not supported. `balanceOf(address(this))` is used directly for idle balance calculations.

---

## 3. Invariants

### Stated Invariants

- `AzothALM`: "Lock seed tokens to dead address to prevent share manipulation" -- `SEED_LOCK = 1e6` minted to `0x...dEaD` on first deposit. (AzothALM.sol:141)
- `LendingAccounting.computeHealthFactor()`: health factor `< 1e18` means liquidatable. (LendingAccounting.sol:41)
- `LendingCore.seize()`: "Bad debt: collateral exhausted but debt remains" -- writes off remaining debt from poolDeposits. (LendingCore.sol:195-203)

### Inferred Invariants

- **Pool solvency**: `poolAvailable + poolBorrowed + earnedFeesStable >= totalSupply * sharePrice`. Derived from `AzothCDP.totalAssets()`. If violated: suppliers cannot fully withdraw.
- **Collateral coverage**: For every user with `owedStable > 0`, `collateralALM * almPrice / owedStable >= liquidationThresholdBps / 10000` OR the position is liquidatable. Derived from `LendingCore.seize()`. If violated: bad debt accrues silently.
- **Fee accounting completeness**: `tokenA.balanceOf(ALM) >= treasuryOwedA + cdpOwedA + (idle portion attributable to LPs)`. Derived from `_idleBalances()`. If violated: fee drains or withdrawals could underflow.
- **Hub-CDP state sync**: `Hub._stakes[user][pool].almHeld == CDP.debts[user].collateralALM` and `Hub._stakes[user][pool].stableDebt == CDP.debts[user].owedStable`. Both are updated independently. If violated: Hub allows operations on stale stake data.
- **Rebalance timing**: `block.timestamp >= lastRebalanceAt + rebalanceCooldownSeconds` must hold before any rebalance. Derived from `_validateRebalancePreconditions()`.

---

## 4. Documentation Quality

| Aspect | Status | Notes |
|--------|--------|-------|
| README | Present | README.md (modified, not yet committed) |
| NatSpec | ~56 annotations | Concentrated in libraries (EngineCore, LendingAccounting, PriceFetcher, TokenMath). Core contracts have minimal NatSpec. |
| Spec/Whitepaper | Missing | No spec or whitepaper found |
| Inline Comments | Sparse | Critical paths (addLiquidity, seize, open) have some comments. Many viewer functions have only "TODO: implement". |

---

## 5. Test Analysis

| Metric | Value | Source |
|--------|-------|--------|
| Test files | 24 | File scan |
| Test functions | 495 | File scan |
| Line coverage | Unavailable -- forge coverage not executed (permission denied) | Coverage tool |
| Branch coverage | Unavailable -- forge coverage not executed (permission denied) | Coverage tool |

### Test Depth

| Category | Count | Contracts Covered |
|----------|-------|-------------------|
| Unit | ~430 | AzothConfig (125), LendingCore (39), Events (34), HubActions (33), EngineRanges (31), EngineViewer (29), EngineCore (26), TokenMath (26), LendingViewer (25), EngineRebalancer (23), EdgeCases (14), AccessControl (12), PriceFetcher (9), Upgradeability (7), Emergency (4) |
| Integration | 32 | FullFlow (8), Rebalance (8), Liquidation (9), MultiPool (7) |
| Fork | 1 | AzothTestBase (createSelectFork) |
| Stateless Fuzz | 10 | FuzzTests (8), TokenMath (2) |
| Stateful Fuzz (Foundry) | 7 | SystemInvariant |
| Security | 9 | AttackVectors |
| Gas | 9 | GasBenchmark |

### Gaps

- **Formal verification**: No Certora, Halmos, HEVM, or Scribble annotations. Given the financial math complexity (ALM share pricing, health factor calculations, fee splitting), formal verification of key invariants would significantly increase confidence.
- **Stateful fuzz depth**: 7 invariant functions in 1 file. The config is set to only 20 runs with depth 10 (`foundry.toml`), which is very low for meaningful stateful fuzzing.
- **Fork test coverage**: Only 1 fork test reference found. Given the protocol's deep integration with Uniswap V3 and Chainlink, fork testing against mainnet state would catch integration edge cases.

---

## 6. Developer & Git History

> Repo shape: normal_dev -- Single developer, 14 commits over 8 days. Active development with recent restructure.

> Analyzed branch: `develope` at `cf20d6e`

### Contributors

| Author | Commits | % of Commits |
|--------|--------:|-------------:|
| Siddharth Patel | 14 | 100% |

### Review & Process Signals

| Signal | Value | Assessment |
|--------|-------|------------|
| Unique contributors | 1 | Single developer |
| Merge commits | 0 of 14 (0%) | No merge commits -- no peer review process |
| Repo age | 2026-03-25 to 2026-04-02 | 8 days |
| Recent source activity (30d) | 14 commits | All development is recent |
| Test co-change rate | Could not determine | Git analysis script could not be executed |

### File Hotspots

| File | Modifications | Note |
|------|-------------:|------|
| src/alm/Transmuter.sol | 8 | Highest churn (now restructured away) |
| src/alm/TransmuterLib.sol | 6 | High churn (restructured) |
| src/cdp/ArcanumLib.sol | 5 | Previously named lending lib |
| src/vault/AthanorLib.sol | 4 | Multiple files at 4 commits |

Note: Hotspot data reflects files from before the recent restructure commit (`cf20d6e`). The current `src/` directory has a completely new structure. Historical hotspots indicate the ALM/transmuter and CDP/lending logic saw the most iteration.

### Technical Debt Markers

| File | Type | Text |
|------|------|------|
| EngineViewer.sol:60,75,106,111,133,138,143,148,211,216,221 | TODO | 11 unimplemented view functions |
| HubViewer.sol:48,53,75 | TODO | 3 unimplemented view functions |
| AzothLens.sol:23-116 | TODO | 15 unimplemented functions (entire contract is stubs) |
| UniV3Math.sol:17,27,33,39 | TODO | 4 unimplemented functions (dead library) |
| EngineRebalancer.sol:42,52 | TODO | 2 unimplemented functions (dead library) |

35 TODO markers across the codebase. While most are in view-only periphery contracts, `UniV3Math` and `EngineRebalancer` are dead code that should be removed.

### Security Observations

- Single-developer codebase with no code review process (0 merge commits). All code has been written by one person over 8 days. This significantly increases the probability of logic errors and missed edge cases.
- Recent major restructure (`cf20d6e`) renamed and reorganized all contracts. This is a high-risk change right before audit -- storage layout compatibility and import correctness should be verified.
- Rapid development pace (14 commits / 8 days) with substantial feature additions suggests the code may not have had time to mature.
- 35 TODO markers indicate incomplete implementation, particularly in view/periphery contracts. While these are read-only, they suggest the codebase is still in active development.
- No formal verification or meaningful stateful fuzzing configuration (20 runs / depth 10 is insufficient).

### Cross-Reference Synthesis

- The ALM transmuter/engine code (highest git hotspot) is also the primary attack surface identified in Section 2 (share price manipulation via Uniswap state). The combination of high code churn and high security criticality warrants deep review of `AzothALM.sol` and `EngineRanges.sol`.
- The CDP lending logic (`ArcanumLib` -> `LendingCore`) was the second-highest churn area and contains the health factor / liquidation math identified as a key attack surface. The recent rename makes historical diff tracking difficult.
- TODO in `EngineRebalancer` aligns with the backwards-compatibility finding in Section 1 -- the library was started but abandoned in favor of inline implementation in AzothALM.
- Single-developer risk amplifies every threat in Section 2 -- no second pair of eyes on oracle integration, liquidation math, or keeper trust boundaries.

---

## X-Ray Verdict

**FRAGILE** -- Single developer, no code review process, no timelock on admin operations. Tests exist with good unit coverage but stateful fuzz config is insufficient and no formal verification.

**Structural facts:**
1. 2100 nSLOC across 6 subsystems with 4 UUPS-upgradeable core contracts, all upgrade-authorized by a single admin role with no timelock.
2. 1 developer wrote 100% of code over 8 days with 0 merge commits, indicating no peer review process.
3. 495 test functions across 24 files including 10 stateless fuzz and 7 invariant tests, but invariant runs configured at 20/10 (runs/depth) which is very low.
4. 35 TODO markers, 2 dead libraries (UniV3Math, EngineRebalancer), and 15+ unimplemented view functions in periphery contracts indicate active development.
5. Chainlink staleness threshold is 86,400s (24h) which is inappropriately long for volatile assets on Arbitrum where typical heartbeat is 3600s.
