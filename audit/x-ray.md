# X-Ray Report

> Azoth Protocol | 2467 nSLOC | 9f5c334 (`develope`) | Foundry | 04/04/26

---

## 1. Protocol Overview

**What it does:** Leveraged Uniswap V3 liquidity provision with integrated CDP lending -- users deposit volatile tokens, the protocol borrows stablecoins, provides concentrated liquidity, and manages rebalancing.

- **Users**: LPs deposit volatile assets (e.g. WETH) for leveraged LP positions; Lenders supply stablecoins to earn yield; Liquidators repay undercollateralized debt for bonus ALM tokens.
- **Core flow**: User deposits volatile via Hub -> Vault borrows stable from CDP -> Vault adds both to ALM -> ALM deploys into Uniswap V3 concentrated liquidity across wide/base/limit ranges.
- **Key mechanism**: Three-range concentrated liquidity management (wide, base, limit) with keeper-driven rebalancing; ALM token represents LP share value; Vault wraps leveraged positions with health factor monitoring.
- **Token model**: ALM token (ERC20, represents LP position in Uniswap V3 pool), Vault shares (ERC4626, represents leveraged position), CDP shares (ERC4626, represents lending position).
- **Admin model**: AzothConfig holds global parameters. ADMIN_ROLE (AccessControl) on Hub and Config. Treasury address controls ALM upgrades, guardian/pause. All admin functions are instant (no timelock).

For a visual overview of the protocol's architecture, see the [architecture diagram](architecture.svg).

### Contracts in Scope

| Subsystem | Key Contracts | nSLOC | Role |
|-----------|--------------|------:|------|
| Engine | AzothALM, AzothALMLib | 860 | Concentrated liquidity management across 3 Uni V3 ranges |
| Vault | AzothVault, AzothVaultLib | 490 | Leveraged LP positions with borrow/repay lifecycle |
| Lending | AzothCDP, LendingCore, LendingAccounting | 400 | Stable lending pool with collateral management and liquidation |
| Hub | AzothHub, HubActions | 280 | User-facing router for position lifecycle |
| Registry | AzothConfig | 260 | Global parameter store, pool registry, role whitelists |
| Libraries | PriceFetcher, TokenMath, UniV3Math | 130 | Chainlink oracle reads, decimal normalization, Uni V3 math |
| Periphery | AzothLens, AzothLensLib | 370 | Read-only aggregation views |
| Viewers | EngineViewer, HubViewer, LendingViewer | 450 | Per-subsystem read-only views |
| Utils | ReentrancyGuardUpgradeable | 40 | Custom reentrancy guard |

### How It Fits Together

**The core trick:** Users deposit volatile (WETH), the protocol borrows matching stablecoins (USDC) from the CDP lending pool, and deploys both into Uniswap V3 concentrated liquidity -- effectively giving the user 2x leveraged LP exposure with automated rebalancing.

### Deposit (User opens leveraged LP)

```
User
 └─ AzothHub.open(poolId, volatileAmount, minALM)
     ├─ HubActions.open()
     │   ├─ WETH.safeTransferFrom(user -> hub -> vault)
     │   └─ AzothVault.depositFor(user, amount, minShares)
     │       ├─ AzothVaultLib.checkTwapGuard()     *TWAP manipulation check*
     │       ├─ AzothCDP.openDebt(vault, borrowStable)
     │       │   └─ USDC.safeTransfer(vault)       *borrow from lending pool*
     │       ├─ AzothALM.addLiquidity(WETH, USDC)
     │       │   ├─ _passiveRebalance()             *drain & redeploy ranges*
     │       │   └─ UniV3Pool.mint()                *deploy to wide/base/limit*
     │       └─ AzothCDP.lockCollateral(vault, almMinted)
     └─ record stake in Hub
```
*State: user's WETH -> borrowed USDC + WETH deployed as concentrated liquidity, tracked as ALM collateral in CDP*

### Withdraw (User closes position)

```
User
 └─ AzothHub.close(poolId, minVolatileOut)
     └─ AzothVault.withdrawFor(user, shares, minOut)
         ├─ AzothCDP.unlockCollateral(vault, almProRata)
         ├─ AzothALM.removeLiquidity(almAmount)
         │   └─ UniV3Pool.burn() + collect()
         ├─ _swapVolatileForDebt() if gotB < debtToRepay
         │   └─ ISwapRouter.exactOutputSingle()    *swap WETH->USDC to cover debt*
         └─ AzothCDP.settleDebt(vault, repayAmount)
             └─ return remaining WETH to user
```

### Rebalance (Keeper adjusts ranges)

```
Keeper
 └─ AzothALM.executeRebalance() [or executeSwapRebalance()]
     ├─ _validatePreconditions()           *cooldown + min tick move + TWAP check*
     ├─ _drainAll()                        *burn all Uni V3 positions*
     ├─ _splitFees()                       *allocate fees to CDP + treasury*
     ├─ [_executeSwap() if swap variant]   *rebalance token ratio via router*
     ├─ buildRanges()                      *compute new wide/base/limit ticks*
     └─ _deployAll()                       *mint new Uni V3 positions*
```

### Liquidation

```
Liquidator
 └─ AzothHub.liquidate(poolId, user, repayAmount)
     └─ AzothVault.liquidateFor(user, liquidator, repayAmount)
         └�� AzothCDP.seize(vault, repayAmount)
             ├─ check healthFactor < 1e18
             ├�� compute almTaken with bonus
             ├─ USDC.safeTransferFrom(liquidator)
             └─ ALM.safeTransfer(liquidator)       *bonus collateral*
```

---

## 2. Threat & Trust Model

### Protocol Threat Profile

> Protocol classified as: **Yield Aggregator / Vault** with **DEX/AMM** and **Lending/Borrowing** characteristics

The primary mechanism is an ERC4626 vault that automates leveraged concentrated liquidity provision (deposit/withdraw/convertToShares pattern with strategy-like deployment into Uniswap V3). The AMM characteristics come from direct Uniswap V3 position management (mint/burn/collect, tick math, range building). The lending characteristics come from the integrated CDP (borrow/repay/liquidate with health factor).

### Actors & Adversary Model

| Actor | Trust Level | Capabilities |
|-------|-------------|-------------|
| ADMIN_ROLE / Treasury | Trusted | All config changes instant (fee params, liquidation thresholds, oracle feeds, pool ranges, keeper/router whitelists, upgrade authority). No timelock on any operational function. Treasury can upgrade AzothALM, AzothVault, AzothCDP via UUPS. UPGRADER_ROLE can upgrade AzothConfig. |
| Keeper | Bounded (whitelisted via config.keeper mapping) | executeRebalance, executeSwapRebalance on ALM; harvestFees on CDP; pause on Vault. Constrained by cooldown, min tick movement, TWAP deviation, max swap slippage. Cannot access user funds directly. |
| User (LP) | Untrusted | open/close/reduce/topUp/payDown positions via Hub. All user operations route through Hub -> Vault -> ALM/CDP. Slippage protection via min parameters. |
| Liquidator | Untrusted | Can liquidate unhealthy positions (healthFactor < 1e18) via Hub. Bounded by maxLiquidationCloseBps (max 50% of debt per liquidation). |
| Lender (CDP supplier) | Untrusted | deposit/withdraw stablecoins to/from CDP (ERC4626). Subject to available liquidity. |

**Adversary Ranking** (ordered by threat level):

1. **Compromised Admin/Treasury** -- Controls all parameter changes instantly with no timelock, can upgrade all core contracts, change oracle feeds, and redirect treasury fees.
2. **Oracle manipulator** -- Price feeds from Chainlink determine health factors, ALM pricing, and liquidation triggers; manipulation impacts the entire lending stack.
3. **Compromised Keeper** -- Can execute swap rebalances with arbitrary router payloads, potentially extracting value through sandwiching or malicious routing.
4. **MEV searcher** -- Can sandwich user deposits/withdraws and rebalance transactions; the `addLiquidity` function passes `0, 0` for min amounts when called from Vault.
5. **First depositor / share inflation attacker** -- Both ALM and Vault have seed lock mechanisms, but the CDP (ERC4626) relies on OpenZeppelin defaults.

See [entry-points.md](entry-points.md) for the full permissionless entry point map.

### Trust Boundaries

1. **Hub -> Vault/CDP boundary**: Hub is the sole user-facing entry point. Vault and CDP check `msg.sender == config.hub() || msg.sender == pool.vault` via `onlyHubOrVault` / `onlyHub` modifiers. If the Hub address in config is changed by admin, all user operations route through the new address.

2. **Keeper -> ALM boundary**: Keeper operations (rebalance, swap rebalance) are constrained by cooldown timer, minimum tick movement, and TWAP deviation checks. However, `executeSwapRebalance` accepts arbitrary `routerPayload` bytes passed to a whitelisted router address -- the keeper controls the exact swap execution path.

3. **Admin parameter boundary**: No timelock exists on any admin function. Admin can instantly change liquidation thresholds, fee parameters, oracle feed addresses, pool ranges, keeper whitelist, router whitelist, and all contract addresses. The only protection is the AccessControl role system itself.

4. **External oracle boundary**: Chainlink feeds are the sole price source. PriceFetcher validates `answer > 0` and staleness < 86400s. No deviation check against previous prices, no fallback oracle.

### Key Attack Surfaces

- **Admin instant parameter changes** -- All AzothConfig setter functions execute instantly with no timelock or delay. Admin can change `liquidationThresholdBps` to make all positions instantly liquidatable, change oracle feeds to a malicious address, change `treasury` to redirect fees, or upgrade all UUPS contracts to drain funds. The attack surface is the entire config + upgrade authority with zero delay.

- **Keeper swap rebalance with arbitrary router payload** -- `executeSwapRebalance` accepts a `SwapInstruction` with `router` (must be whitelisted) and `routerPayload` (arbitrary bytes). A compromised keeper can craft payloads to extract value via unfavorable swap routes. Mitigations exist (TWAP check, `minReceived`, `maxSwapSlippageBps`) but slippage is checked against keeper-provided `minReceived`, not a protocol-derived bound.

- **Vault-to-ALM zero slippage on internal calls** -- When Vault calls `engine.addLiquidity(volatileAmount, borrowStable, 0, 0, address(this))`, it passes `0, 0` for min amounts. This is intentional (Vault trusts ALM), but if the Uniswap pool is manipulated between the TWAP check and the mint, the Vault may receive fewer ALM tokens than expected.

- **ALM addLiquidity share calculation via spot price** -- When `supply > 0`, `addLiquidity` computes `minted` shares using the current `sqrtPriceX96` from `uniPool.slot0()`. A price manipulation in the same block could inflate or deflate the share price. The TWAP guard in AzothVaultLib partially mitigates this for Vault-routed deposits but not for direct ALM calls.

- **CDP ERC4626 first-depositor risk** -- AzothCDP extends OZ `ERC4626Upgradeable` without virtual offset or minimum deposit. While ALM and Vault have `seedLock` mechanisms, the CDP lending pool does not. A first depositor could inflate share price via donation to steal from subsequent depositors.

- **Liquidation health factor based on totalHoldingsWithFees** -- Health factor uses ALM token price derived from total holdings including pending fees. A large fee accumulation that hasn't been harvested could inflate ALM price, delaying liquidations of positions that should be underwater.

### Upgrade Architecture Concerns

- **4 UUPS upgradeable contracts** (AzothALM, AzothVault, AzothCDP, AzothConfig) with no timelock on upgrades. `_authorizeUpgrade` on ALM, Vault, CDP checks `msg.sender == config.treasury()`. Config checks `onlyRole(UPGRADER_ROLE)`. A single key compromise enables replacement of all core logic.

- **Storage gap inconsistency** -- AzothALM has `uint256[24] __gap`, AzothVault has `uint256[25] __gap`, AzothCDP has `uint256[24] __gap`, AzothConfig has `uint256[35] __gap`, AzothHub has `uint256[30] __gap`. Gap sizes should be verified against total storage slot usage to ensure upgrade safety.

- **Custom storage slot pattern** -- All core contracts use a `keccak256("azoth.X.state")` pattern for library state storage. This is sound but requires careful verification that slot calculations don't collide with the OZ upgradeable storage layout.

- **console2 import in production** -- `AzothALM.sol` imports `forge-std/console2.sol` and has `console2.log` calls in `addLiquidity`. This is a debug artifact that should be removed before production deployment.

### Protocol-Type Concerns

**As a Yield Aggregator / Vault:**
- Share price calculation in `AzothVaultLib.computeTotalAssets` converts ALM collateral to USD then subtracts debt USD to get equity, then converts equity back to volatile tokens. Each conversion step introduces rounding that could be exploited with precision attacks.
- `totalAssets()` returning 0 when `collateralUSD <= debtUSD` means vault shares become worthless even if there's residual value -- users holding shares during a brief underwater period lose the ability to withdraw.

**As a DEX/AMM:**
- The three-range strategy (wide/base/limit) deploys liquidity across overlapping tick ranges. During `_deployAll`, the budget allocation uses `_ratioB` which can return `type(uint256).max` when `sqrtPriceX96 >= sqrtU`, potentially causing arithmetic overflow in downstream calculations.

**As a Lending/Borrowing:**
- Bad debt handling in `LendingCore.seize` absorbs losses first from `earnedFeesStable`, then from `poolDeposits`. If bad debt exceeds fees, lender deposits are directly reduced -- this socializes losses but without explicit notification to lenders.

### Temporal Risk Profile

**Deployment & Initialization:**
- All 4 upgradeable contracts use `initializer` modifier correctly with `_disableInitializers()` in constructors.
- First deposit to ALM and Vault is protected by `seedLock` (dead address mint). CDP lacks this protection.
- AzothConfig.initialize grants all roles (DEFAULT_ADMIN, ADMIN, UPGRADER, GUARDIAN) to deployer -- must be transferred to multisig post-deployment.

**Market Stress:**
- Chainlink staleness threshold is 86400s (24h) which is generous -- during rapid price movements, a 24h-old price can be significantly stale for volatile assets.
- Liquidation cascades: if ALM token price drops rapidly (Uniswap pool moves significantly), multiple vault positions may become liquidatable simultaneously, and the CDP pool may not have sufficient available stablecoins to process all liquidations.
- `_swapVolatileForDebt` in AzothVaultLib uses a try/catch with fail-open: if the swap fails, the user receives less volatile back without the debt being fully repaid. The remaining debt stays with the vault, not the user.

### Composability & Dependency Risks

**Dependency Risk Map:**

> **Uniswap V3 Pool** -- via `AzothALM:mint/burn/collect/slot0/observe/positions`
> - Assumes: Standard Uniswap V3 pool behavior, correct fee growth accounting, atomic mint callbacks
> - Validates: Pool address set at initialization, mint callback checks `msg.sender == uniPool`
> - Mutability: Immutable (Uniswap V3 pools are not upgradeable)
> - On failure: Reverts propagate up; no fallback

> **Chainlink Price Feeds** -- via `PriceFetcher.readUSD(feed)`
> - Assumes: Price > 0, updated within 86400s, correct decimals
> - Validates: `answer > 0`, `updatedAt != 0 && block.timestamp - updatedAt < 86400`
> - Mutability: Feed address changeable by admin instantly via `setPoolFeeds`
> - On failure: Reverts (no fallback oracle)

> **Uniswap V3 SwapRouter** -- via `AzothVaultLib._swapVolatileForDebt` and `AzothALMLib._executeSwap`
> - Assumes: Router executes swap correctly, returns expected amounts
> - Validates: Router must be whitelisted in `config.swapRouter`. ALM checks `minReceived`. Vault uses try/catch.
> - Mutability: Router whitelist changeable by admin
> - On failure: ALM reverts on `SwapFailed` or `SlippageSwap`. Vault's try/catch fails open (user gets less).

**Token Assumptions** (unvalidated only):
- **Volatile token (WETH)**: Uses SafeERC20. Assumes no fee-on-transfer, no rebasing. Code uses `safeTransferFrom` amounts directly without balance-before/after checks in Hub transfers.
- **Stable token (USDC)**: Uses SafeERC20. Assumes no fee-on-transfer. USDC is upgradeable and can blacklist addresses -- if the Vault or CDP address is blacklisted, all operations freeze.

---

## 3. Invariants

### Stated Invariants

- ALM share price targets $1 at first deposit: "Price ALM token at $1: mint tokens = total USD value" (`AzothALM.sol:222`)
- Health factor < 1e18 means liquidatable: "< 1e18 means liquidatable" (`LendingAccounting.sol:21`)
- Seed lock prevents share inflation: dead address receives `seedLock` tokens on first mint (`AzothALM.sol:229`, `AzothVault.sol:154`)

### Inferred Invariants

- **CDP pool solvency**: `poolAvailable + poolBorrowed + earnedFeesStable == totalAssets()`. Derived from `LendingAccounting.computeTotalAssets`. If violated: lender shares mispriced.
- **Vault accounting consistency**: `totalCollateralALM * almPrice >= totalDebtStable * stablePrice * liquidationThreshold` for healthy state. Derived from `AzothVaultLib.computeHealthFactor`. If violated: position becomes liquidatable.
- **Fee accounting**: `cdpOwedA + cdpOwedB + treasuryOwedA + treasuryOwedB <= tokenA.balanceOf(ALM) + tokenB.balanceOf(ALM)`. Reserved fees must not exceed balances. If violated: fee withdrawal reverts or steals from LP capital.
- **Range integrity**: `wLower < wUpper`, `bLower < bUpper`, `lLower < lUpper` (or all zeros for uninitialized). Wide range is widest, base is medium, limit is narrowest. If violated: Uniswap mints revert or deploy to wrong ticks.
- **Supply cap**: `totalSupply() <= supplyCap` when `supplyCap > 0`. Checked after mint in `addLiquidity`. If violated: unbounded minting dilutes existing holders.

---

## 4. Documentation Quality

| Aspect | Status | Notes |
|--------|--------|-------|
| README | Present | README.md at root |
| NatSpec | ~41 annotations | Concentrated in libraries (TokenMath, LendingAccounting). Core contracts have minimal NatSpec. |
| Spec/Whitepaper | Missing | No spec, whitepaper, or design document found |
| Inline Comments | Sparse | Some explanatory comments in math-heavy sections (AzothALMLib range building). Core logic (Hub, Vault) has section headers but limited inline explanation. |

---

## 5. Test Analysis

| Metric | Value | Source |
|--------|-------|--------|
| Test files | 27 | File scan (always reliable) |
| Test functions | 570 | File scan (always reliable) |
| Line coverage | Pending | Coverage tool (requires compilation) |
| Branch coverage | Pending | Coverage tool (requires compilation) |

### Test Depth

| Category | Count | Contracts Covered |
|----------|-------|-------------------|
| Unit | ~500+ | AzothConfig, EngineCore, EngineRanges, EngineViewer, EngineRebalancer, HubActions, LendingCore, LendingViewer, TokenMath, PriceFetcher, UserFlow, EdgeCases, Emergency, AccessControl, Events, Upgradeability |
| Integration | ~50 | FullFlow, Rebalance, RebalanceScenarios, MultiPool, VaultFlowTest, Liquidation |
| Fork | 1 | AzothTestBase (createSelectFork) |
| Stateless Fuzz | 10 | FuzzTests, TokenMath |
| Stateful Fuzz (Foundry) | 7 | SystemInvariant |
| Stateful Fuzz (Echidna) | 0 | none |
| Stateful Fuzz (Medusa) | 0 | none |
| Formal Verification (Certora) | 0 | none |
| Formal Verification (Halmos) | 0 | none |
| Formal Verification (HEVM) | 0 | none |

### Gaps

- **No formal verification** for math-heavy components (AzothALMLib range math, liquidity calculations, health factor computation). Given the protocol's reliance on precise Uniswap V3 tick math and multi-step price conversions, formal verification of core invariants would significantly increase confidence.
- **Limited stateful fuzzing** -- 7 invariant functions is a start but should cover more edge cases around liquidation cascades, concurrent deposit/withdraw under price movement, and CDP pool utilization boundaries.
- **No Echidna/Medusa** -- Stateful fuzz testing with alternative tools would provide additional coverage of state machine transitions.
- **Security-specific tests exist** (AttackVectors.t.sol with 9 test functions) -- good practice.

---

## 6. Developer & Git History

> Repo shape: normal_dev -- Normal development history with 20 commits over ~10 days from a single developer. All 17 source-touching commits occurred within 30 days.

### Contributors

| Author | Commits | Source Lines (+/-) | % of Source Changes |
|--------|--------:|--------------------|--------------------:|
| Siddharth Patel | 20 | 100% | 100% |

### Review & Process Signals

| Signal | Value | Assessment |
|--------|-------|------------|
| Unique contributors | 1 | Single-developer project |
| Merge commits | 0 of 20 (0%) | No merge commits -- likely no peer review process |
| Repo age | 2026-03-25 to 2026-04-04 | 10 days |
| Recent source activity (30d) | 17 commits | Very active -- entire development in 10 days |
| Test co-change rate | Could not determine | Git analysis script unavailable |

### File Hotspots

| File | Modifications | Note |
|------|-------------:|------|
| src/alm/Transmuter.sol (now AzothALM) | 8 | Highest churn -- renamed and restructured |
| src/core/engine/AzothALM.sol | 6 | Core ALM logic -- actively modified |
| src/alm/TransmuterLib.sol (now AzothALMLib) | 6 | Core math library |

Note: Hotspot data reflects files across the repo's full history including renamed files from earlier contract names (Transmuter -> AzothALM, Athanor -> AzothVault, Arcanum -> AzothCDP, etc.). Commit cf20d6e restructured the entire repo.

### Security-Relevant Commits

| SHA | Date | Subject | Score | Key Signal |
|-----|------|---------|------:|------------|
| c53bfc7 | recent | fix: for share price also consider unclaimed fees | 7 | Fixes share pricing to include pending fees -- affects ALM token valuation |
| 74a0a67 | recent | fix: stack too deep & bytecode size | 5 | Structural refactor for compiler limits -- code moved between contracts |
| e5e5775 | recent | fix: return pending fees in the lens | 5 | Corrects fee reporting in view functions |

### Technical Debt Markers

No TODO/FIXME/HACK comments found in source files.

However, `AzothALM.sol` contains `console2.log` debug statements in `addLiquidity` (lines 205-206, 260-261, 268) which should be removed before production.

### Security Observations

- **Single-developer risk**: 100% of code written by one developer with no merge commits, indicating no formal code review process. For a protocol managing leveraged positions with real funds, peer review is critical.
- **Rapid development**: Entire codebase built in 10 days with 20 commits. The velocity suggests potential for overlooked edge cases, particularly in complex math (range building, fee splitting, health factor computation).
- **Significant restructuring mid-development**: Commit cf20d6e renamed all core contracts (Transmuter->AzothALM, Athanor->AzothVault, etc.) and restructured the repo. Post-rename commits include optimization and fix commits, suggesting the new structure wasn't fully validated before being adopted.
- **Fix commits touching pricing**: Two fix commits (c53bfc7, e5e5775) specifically address share price and fee calculations -- these are security-sensitive areas where bugs can lead to fund loss.

### Cross-Reference Synthesis

- AzothALM is flagged in both the Threat Model (share price manipulation attack surface) AND git history (highest modification count + fix commit c53bfc7) -- prioritize for deep review.
- The CDP first-depositor risk (Section 2, Key Attack Surfaces) has no corresponding test in the security test suite -- verify if AttackVectors.t.sol covers this scenario.
- Fix commit c53bfc7 ("for share price also consider unclaimed fees") directly impacts the ALM token pricing used in health factor calculations (Section 3, vault accounting invariant) -- verify the fix is complete and doesn't introduce new accounting inconsistencies.
- The admin instant-parameter-change attack surface (Section 2) combined with zero merge commits (no review) means parameter changes in production have no oversight mechanism at any level.

---

## X-Ray Verdict

**ADEQUATE** -- The protocol has a solid test suite (570 test functions including fuzz and invariant tests) and clear access control boundaries, but lacks formal verification for math-heavy components, has no timelock on admin operations, and was developed by a single developer with no peer review evidence.

**Structural facts:**
1. 2467 nSLOC across 9 subsystems with 4 UUPS upgradeable contracts, all upgradeable instantly by treasury/admin.
2. 570 test functions across 27 test files including 10 stateless fuzz functions and 7 foundry invariant tests. No formal verification.
3. Single developer wrote 100% of code in 10 days with 0 merge commits.
4. 41 NatSpec annotations concentrated in libraries; core contracts have minimal documentation. No spec or whitepaper.
5. Debug `console2.log` statements remain in production code (`AzothALM.addLiquidity`).
