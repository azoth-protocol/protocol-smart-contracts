# 🔐 Security Review — Azoth Protocol

---

## Scope

|                                  |                                                        |
| -------------------------------- | ------------------------------------------------------ |
| **Mode**                         | ALL / default                                          |
| **Files reviewed**               | `AzothALM.sol` · `EngineViewer.sol` · `EngineRanges.sol`<br>`EngineRebalancer.sol` · `AzothHub.sol` · `HubViewer.sol`<br>`HubActions.sol` · `AzothCDP.sol` · `LendingViewer.sol`<br>`LendingAccounting.sol` · `LendingCore.sol` · `AzothConfig.sol`<br>`AzothVault.sol` · `PriceFetcher.sol` · `TokenMath.sol`<br>`UniV3Math.sol` · `AzothLens.sol` · `ReentrancyGuardUpgradeable.sol` |
| **Confidence threshold (1-100)** | 80                                                     |
| **Agents completed**             | 7 of 8                                                 |

---

## Findings

[95] **1. Vault share minting uses post-deposit totalAssets(), diluting new depositors**

`AzothVault.depositFor` · Confidence: 95 · [agents: 7]

**Description**
`depositFor` updates `totalCollateralALM` and `totalDebtStable` (lines 199-201) BEFORE computing shares via `totalAssets()` (line 210). The new deposit's equity is already included in the denominator, so `sharesMinted = volatileAmount * supply / inflatedAssets` yields fewer shares than the depositor deserves. Every depositor after the first is systematically short-changed, transferring value to existing holders.

**Fix**

```diff
+       // Snapshot totalAssets BEFORE state update
+       uint256 supply = totalSupply();
+       uint256 assetsBefore = totalAssets();
+
        // Update state
        totalCollateralALM += almMinted;
        totalDebtStable += borrowStable;
        totalDepositedVolatile += volatileAmount;

        // Mint vault shares
-       uint256 supply = totalSupply();
        if (supply == 0) {
            sharesMinted = volatileAmount - seedLock;
            _mint(DEAD, seedLock);
            _mint(user, sharesMinted);
        } else {
-           uint256 assets = totalAssets();
-           sharesMinted = assets > 0 ? volatileAmount * supply / assets : volatileAmount;
+           sharesMinted = assetsBefore > 0 ? volatileAmount * supply / assetsBefore : volatileAmount;
            _mint(user, sharesMinted);
        }
```
---

[95] **2. withdrawFor deducts full proportional debt but may repay less, desyncing vault from CDP**

`AzothVault.withdrawFor` · Confidence: 95 · [agents: 7]

**Description**
When ALM returns insufficient stable to cover proportional debt (`gotB < debtToRepay`), only `stableForDebt = min(gotB, debtToRepay)` is repaid to CDP, but `totalDebtStable -= debtToRepay` always subtracts the full amount. This permanently desyncs the vault's debt tracking from the CDP's actual recorded debt, making health factor calculations incorrect and creating insolvency for last withdrawers. The same bug exists in `reduceFor`.

**Fix**

```diff
-       totalDebtStable -= debtToRepay;
+       totalDebtStable -= stableForDebt;
```

Apply the same fix in `reduceFor`.

---

[95] **3. Liquidation share-burn calculation uses post-seizure totalCollateralALM**

`HubActions.liquidate` · Confidence: 95 · [agents: 7]

**Description**
After `vault.liquidateFor` decrements `totalCollateralALM` by `almSeized`, `HubActions` reads the already-reduced value to compute `sharesToBurn = stake.vaultShares * almSeized / vault.totalCollateralALM()`. This makes the denominator smaller than intended, over-burning shares from the liquidated user. If `almSeized` equals total collateral, the denominator is 0, causing a revert that blocks liquidation entirely.

**Fix**

```diff
+       uint256 preSeizeCollateral = vault.totalCollateralALM();
        uint256 almSeized = vault.liquidateFor(user, msg.sender, repayAmount);

        IAzothHub.Stake storage stake = stakes[user][poolId];
        if (stake.vaultShares > 0) {
-           uint256 sharesToBurn = stake.vaultShares * almSeized / vault.totalCollateralALM();
+           uint256 sharesToBurn = preSeizeCollateral > 0 ? stake.vaultShares * almSeized / preSeizeCollateral : 0;
            stake.vaultShares -= sharesToBurn > stake.vaultShares ? stake.vaultShares : sharesToBurn;
        }
```
---

[90] **4. CDP harvestFees strands volatile (WETH) fees permanently**

`AzothCDP.harvestFees` · Confidence: 90 · [agents: 5]

**Description**
`harvestFees` calls `engine.drainCdpFees()` which transfers both `feeA` (WETH) and `feeB` (USDC) to the CDP. Only `feeB` is accounted via `earnedFeesStable += feeB`. The WETH sits in the CDP contract with no recovery mechanism, permanently stranding value that should benefit CDP suppliers.

**Fix**

```diff
    function harvestFees() external override onlyKeeper nonReentrant {
        (uint256 feeA, uint256 feeB) = engine.drainCdpFees();

-       uint256 stableEquivalent = feeB;
-       earnedFeesStable += stableEquivalent;
+       earnedFeesStable += feeB;
+
+       // Transfer volatile fees to treasury (cannot be accounted in stable-only pool)
+       if (feeA > 0) {
+           IERC20(config.getPool(poolId).volatile).safeTransfer(config.treasury(), feeA);
+       }

-       emit FeesHarvested(feeA, feeB, stableEquivalent);
+       emit FeesHarvested(feeA, feeB, feeB);
    }
```
---

[85] **5. _tryPassiveRebalance is dead code — vault not authorized as keeper**

`AzothVault._tryPassiveRebalance` · Confidence: 85 · [agents: 7]

**Description**
`_tryPassiveRebalance()` calls `engine.executeRebalance()` which has `onlyKeeper` modifier. The vault is not a keeper. The call always reverts, silently caught by try/catch. The documented "passive rebalance before deposit" feature never executes, causing deposits into potentially stale ranges.

**Fix**

```diff
-   function _tryPassiveRebalance() internal {
-       try engine.executeRebalance() {} catch {}
-   }
+   function _tryPassiveRebalance() internal {
+       // Only attempt if vault is a keeper; otherwise skip
+       if (config.keeper(address(this))) {
+           try engine.executeRebalance() {} catch {}
+       }
+   }
```

Additionally, register the vault as a keeper during deployment:
```diff
+   config.setKeeper(address(vault), true);
```
---

[85] **6. Partial removeLiquidity over-credits CDP/treasury fees**

`AzothALM._computeRemoval` · Confidence: 85 · [agents: 4]

**Description**
During partial withdrawal, `withdrawProportional` collects ALL unclaimed fees from each Uniswap V3 range (not just proportional to `burnAmount`). `splitFees` then credits CDP and treasury with their share of the FULL fee amount. But only `burnAmount/supply` fraction of the vault's fee portion goes to the withdrawer. This means CDP/treasury receive their cut of fees belonging to non-withdrawing LPs.

**Fix**

```diff
-       EngineRebalancer.splitFees(s, feesA, feesB);
+       uint256 proportionalFeesA = FullMath.mulDiv(feesA, burnAmount, supply);
+       uint256 proportionalFeesB = FullMath.mulDiv(feesB, burnAmount, supply);
+       EngineRebalancer.splitFees(s, proportionalFeesA, proportionalFeesB);
```
---

[85] **7. liquidateFor doesn't account for CDP's internal repay cap**

`AzothVault.liquidateFor` · Confidence: 85 · [agents: 2]

**Description**
When `cdp.seize` internally caps `repayAmount` at `maxLiquidationCloseBps`, the vault still decrements `totalDebtStable` by the uncapped original amount. The excess USDC stays stranded in the vault. The liquidator overpays and the debt tracking desyncs.

**Fix**

```diff
    function liquidateFor(address, address liquidator, uint256 repayAmount) external override onlyHub nonReentrant returns (uint256 almSeized) {
        stable.forceApprove(address(cdp), repayAmount);
+       uint256 stableBefore = stable.balanceOf(address(this));
        almSeized = cdp.seize(address(this), repayAmount);
+       uint256 actualRepaid = stableBefore - stable.balanceOf(address(this));

-       totalCollateralALM -= almSeized > totalCollateralALM ? totalCollateralALM : almSeized;
-       totalDebtStable -= repayAmount > totalDebtStable ? totalDebtStable : repayAmount;
+       totalCollateralALM -= almSeized > totalCollateralALM ? totalCollateralALM : almSeized;
+       totalDebtStable -= actualRepaid > totalDebtStable ? totalDebtStable : actualRepaid;

+       // Refund excess USDC to liquidator
+       uint256 excess = stable.balanceOf(address(this));
+       if (excess > 0) stable.safeTransfer(liquidator, excess);
+
        IERC20(address(engine)).safeTransfer(liquidator, almSeized);
    }
```
---

[82] **8. onlyGuardian modifier includes keepers — overly permissive**

`AzothALM.onlyGuardian` / `AzothCDP.onlyGuardian` · Confidence: 82 · [agents: 2]

**Description**
The `onlyGuardian` modifier allows `config.keeper(msg.sender)`, giving automated keeper bots the power to call `emergencyExitPool()` and `pause()`. A compromised keeper can drain all Uniswap positions to idle balances and freeze the protocol. Documentation states guardian should be a "2-of-5 multisig."

**Fix**

```diff
    modifier onlyGuardian() {
-       if (msg.sender != config.hub() && !config.keeper(msg.sender) && msg.sender != config.treasury()) revert NotGuardian();
+       if (msg.sender != config.treasury()) revert NotGuardian();
        _;
    }
```
---

[80] **9. CDP _withdraw can break poolDeposits >= poolBorrowed invariant**

`AzothCDP._withdraw` · Confidence: 80 · [agents: 1, promoted via partial-path completion]

**Description**
When a supplier withdraws assets that include earned fees (`totalAssets > poolDeposits`), `_withdraw` reduces `poolDeposits` by `min(assets, poolDeposits)` but `poolBorrowed` is unchanged. After fee-inclusive withdrawals, `poolBorrowed` can exceed `poolDeposits`, causing the utilization check in `openDebt` to permanently exceed `maxUtilizationBps`, blocking all new borrows.

---

Findings List

| # | Confidence | Title |
|---|---|---|
| 1 | [95] | Vault share minting uses post-deposit totalAssets(), diluting new depositors |
| 2 | [95] | withdrawFor deducts full proportional debt but may repay less, desyncing vault from CDP |
| 3 | [95] | Liquidation share-burn calculation uses post-seizure totalCollateralALM |
| 4 | [90] | CDP harvestFees strands volatile (WETH) fees permanently |
| 5 | [85] | _tryPassiveRebalance is dead code — vault not authorized as keeper |
| 6 | [85] | Partial removeLiquidity over-credits CDP/treasury fees |
| 7 | [85] | liquidateFor doesn't account for CDP's internal repay cap |
| 8 | [82] | onlyGuardian modifier includes keepers — overly permissive |
| 9 | [80] | CDP _withdraw can break poolDeposits >= poolBorrowed invariant |

---

## Leads

_Vulnerability trails with concrete code smells where the full exploit path could not be completed in one analysis pass. These are not false positives — they are high-signal leads for manual review. Not scored._

- **TWAP guard silent bypass on young pools** — `AzothVault._checkTwapGuard` — Code smells: try/catch on `pool.observe()` silently skips TWAP check if it reverts — Exploitable on newly deployed pools with insufficient oracle cardinality; attacker could bypass flashloan protection.

- **setLiquidationThresholdBps missing bounds** — `AzothConfig.setLiquidationThresholdBps` — Code smells: no min/max validation — Admin can set to 0 (division-by-zero in health factor) or absurdly high (instant mass liquidation).

- **Unsafe uint128 downcast in fee accumulators** — `EngineRebalancer._splitFees` — Code smells: `uint128()` cast from uint256 silently truncates — Theoretical truncation if fees exceed uint128 max; unlikely for WETH/USDC but risky for exotic tokens.

- **Dangling approval in HubActions.open** — `HubActions.open` — Code smells: `forceApprove(vault, amount)` followed by `safeTransfer` (not `transferFrom`) — Unused approval remains; exploitable only if vault upgrade adds a pull path.

- **Oracle price divergence between borrow and share valuation** — `AzothVault.depositFor` — Code smells: borrow uses pool sqrtPriceX96 while share price uses Chainlink — Within TWAP tolerance (~1%), systematic arbitrage is possible by depositing when pool > oracle and withdrawing when they converge.

- **First-deposit manipulation on ALM** — `AzothALM.addLiquidity` — Code smells: `minted = max(usedA, usedB)` on first deposit — Single-sided USDC-only first deposit reverts because amount < seedLock scaled to volatile decimals.

---

> ⚠️ This review was performed by an AI assistant. AI analysis can never verify the complete absence of vulnerabilities and no guarantee of security is given. Team security reviews, bug bounty programs, and on-chain monitoring are strongly recommended. For a consultation regarding your projects' security, visit [https://www.pashov.com](https://www.pashov.com)
