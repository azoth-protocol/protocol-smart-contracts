# Security Review — Azoth Protocol

---

## Scope

|                                  |                                                        |
| -------------------------------- | ------------------------------------------------------ |
| **Mode**                         | ALL (default)                                          |
| **Files reviewed**               | `AzothCDP.sol` · `LendingCore.sol` · `LendingAccounting.sol`<br>`LendingViewer.sol` · `AzothConfig.sol` · `AzothALM.sol`<br>`EngineViewer.sol` · `EngineCore.sol` · `EngineRanges.sol`<br>`EngineRebalancer.sol` · `AzothHub.sol` · `HubActions.sol`<br>`HubViewer.sol` · `PriceFetcher.sol` · `TokenMath.sol`<br>`UniV3Math.sol` · `AzothLens.sol` |
| **Confidence threshold (1-100)** | 80                                                     |

---

## Findings

[97] **1. AzothCDP `onlyGuardian` and `onlyAdmin` modifiers are empty — anyone can pause/unpause**

`AzothCDP.pause` / `AzothCDP.unpause` · Confidence: 97 · [agents: 8]

**Description**
The `onlyGuardian` modifier (line 74) and `onlyAdmin` modifier (line 78) in AzothCDP have empty bodies — they contain only `_;` with no access check. Any address can call `pause()` to freeze all CDP operations (deposits, withdrawals, borrows, liquidations, collateral ops) or call `unpause()` to reverse a legitimate emergency pause. This enables griefing-DoS of the entire lending system and can be chained: an attacker pauses to block liquidations while underwater positions accumulate bad debt, then unpauses to allow continued borrowing. AzothALM has proper implementations of these same modifiers.

**Fix**

```diff
  modifier onlyGuardian() {
+     require(msg.sender == config.hub() || config.keeper(msg.sender) || msg.sender == config.treasury(), "NOT_GUARDIAN");
      _;
  }

  modifier onlyAdmin() {
+     require(msg.sender == config.hub() || msg.sender == config.treasury(), "NOT_ADMIN");
      _;
  }
```
---

[95] **2. Hub `liquidate()` never updates the user's Stake — permanently desyncs Hub and CDP accounting**

`HubActions.liquidate` · Confidence: 95 · [agents: 6]

**Description**
`HubActions.liquidate()` (line 237) calls `cdp.seize(user, repayAmount)` which updates `debts[user].owedStable` and `debts[user].collateralALM` in the CDP, but the `stakes` parameter is explicitly unused (`/* stakes */`). After a liquidation, the Hub's `_stakes[user][poolId].almHeld` and `.stableDebt` retain pre-liquidation values. When the user later calls `close()`, the Hub tries `cdp.unlockCollateral(msg.sender, stake.almHeld)` with the stale (larger) ALM amount, which reverts with `EXCEEDS_COLLATERAL` — permanently locking the user out of their position. Additionally, `poolTotalDepositsVolatile` and `poolUserCount` are never decremented for liquidated users.

**Fix**

```diff
  function liquidate(
      HubState storage s,
-     mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage, /* stakes */
+     mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
      bytes32 poolId,
      address user,
      uint256 repayAmount
  ) internal {
      // ... existing seize call ...
      uint256 almTaken = cdp.seize(user, repayAmount);
+
+     // Sync Hub stake with CDP state post-liquidation
+     IAzothHub.Stake storage stake = stakes[user][poolId];
+     stake.almHeld -= almTaken;
+     stake.stableDebt -= (stake.stableDebt > repayAmount ? repayAmount : stake.stableDebt);

      IERC20(address(IAzothALM(pool.engine))).safeTransfer(msg.sender, almTaken);
  }
```
---

[93] **3. `HubActions.close()` deletes stake even with partial debt repayment — orphans bad debt in CDP**

`HubActions.close` · Confidence: 93 · [agents: 7]

**Description**
In `close()` (line 100), when `gotB < debtToRepay` (e.g., due to impermanent loss), only `gotB` is repaid via `settleDebt`. Then at line 116, `delete stakes[msg.sender][poolId]` wipes the Hub's record unconditionally. The CDP still has `debts[user].owedStable > 0` with zero collateral (already unlocked). This orphaned debt permanently inflates `poolBorrowed` and `totalOwedStable`, reducing `poolAvailable` and blocking other LP depositors from withdrawing. There is no mechanism to recover this orphaned debt since the Hub has no record of the user's obligation.

**Fix**

```diff
+ uint256 debtRemaining = debtToRepay - stableForDebt;
+ require(debtRemaining == 0, "INSUFFICIENT_STABLE_FOR_DEBT");
+
  // Clear stake
  uint256 deposited = stake.depositedVolatile;
  delete stakes[msg.sender][poolId];
```
---

[92] **4. `unlockCollateral` skips health check when removing all collateral while debt exists**

`LendingCore.unlockCollateral` · Confidence: 92 · [agents: 8]

**Description**
At line 91-105, when `almAmount == d.collateralALM` (full removal), `remaining == 0` and the health factor check is entirely skipped. The comment says "debt will be settled in the next step" but this is never enforced atomically. Combined with Finding #3, the `close()` flow can leave zero collateral with outstanding debt. The CDP's `unlockCollateral` itself provides no guarantee that debt settlement follows.

**Fix**

```diff
  if (d.owedStable > 0) {
      uint256 remaining = d.collateralALM - almAmount;
-     // If all collateral is being removed, skip the health check.
-     // This is the full-close path — debt will be settled in the next step.
-     if (remaining > 0) {
+     if (remaining > 0 || d.owedStable > 0) {
+         if (remaining == 0) revert("SETTLE_DEBT_FIRST");
          IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
```
---

[91] **5. Any keeper can upgrade AzothALM via UUPS — compromised bot drains all funds**

`AzothALM._authorizeUpgrade` · Confidence: 91 · [agents: 4]

**Description**
`_authorizeUpgrade` (line 85) allows `config.hub()` or any address where `config.keeper(account)` returns true to upgrade the proxy implementation. Keepers are automated bots meant for rebalancing — they have higher compromise risk than admin keys. A compromised keeper can call `upgradeToAndCall()` with a malicious implementation that drains all Uniswap V3 positions and idle token balances. This contrasts with `AzothConfig` which uses a dedicated `UPGRADER_ROLE`.

**Fix**

```diff
  function _authorizeUpgrade(address) internal view override {
-     require(config.hub() == msg.sender || hasRole(msg.sender), "UNAUTHORIZED");
+     require(msg.sender == config.treasury(), "NOT_ADMIN");
  }
```
---

[90] **6. `TokenMath.toUSD`/`fromUSD` expect 8-decimal Chainlink prices but receive WAD-scaled prices from `PriceFetcher.readUSD`**

`TokenMath.toUSD` / `TokenMath.fromUSD` · Confidence: 90 · [agents: 8]

**Description**
`PriceFetcher.readUSD()` normalizes Chainlink answers to WAD (18 decimals): `uint256(answer) * 10 ** (18 - feedDecimals)`. However, `TokenMath.toUSD()` divides by `CHAINLINK_BASE = 1e8`, and `fromUSD()` multiplies by `1e8` — both assume raw 8-decimal Chainlink prices. In `HubActions.open()` line 47, the chain `fromUSD(toUSD(amt, volPriceWAD, dec), stabPriceWAD, dec)` happens to cancel the scaling errors (the 1e10 inflation in `toUSD` is undone by `fromUSD`), so borrow amounts are currently correct. However, `_computeALMPrice` in LendingCore correctly divides by `1e18` (line 224-225), meaning the two subsystems use incompatible price conventions. Any future caller using `toUSD` or `fromUSD` independently will get results off by 1e10.

**Fix**

```diff
  function toUSD(uint256 amount, uint256 priceUSD, uint8 dec) internal pure returns (uint256) {
-     return normalize(amount, dec) * priceUSD / CHAINLINK_BASE;
+     return normalize(amount, dec) * priceUSD / WAD;
  }

  function fromUSD(uint256 valueWAD, uint256 priceUSD, uint8 dec) internal pure returns (uint256) {
-     return denormalize(valueWAD * CHAINLINK_BASE / priceUSD, dec);
+     return denormalize(valueWAD * WAD / priceUSD, dec);
  }
```
---

[88] **7. `AzothCDP._withdraw` underflows `poolDeposits` when users withdraw earned fees**

`AzothCDP._withdraw` · Confidence: 88 · [agents: 4]

**Description**
`totalAssets()` returns `poolAvailable + poolBorrowed + earnedFeesStable`. ERC4626 computes withdrawal `assets` from `totalAssets()`, which includes fees. But `_withdraw` (line 98) does `poolDeposits -= assets`. If `earnedFeesStable > 0`, share value exceeds 1:1, and a user redeeming all shares gets `assets > poolDeposits`, causing arithmetic underflow revert. LP depositors cannot withdraw their fair share of earned fees through the standard ERC4626 path.

**Fix**

```diff
  function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
      require(poolAvailable >= assets, "INSUFFICIENT_AVAILABLE");
-     poolDeposits -= assets;
+     uint256 depositReduction = assets > poolDeposits ? poolDeposits : assets;
+     poolDeposits -= depositReduction;
+     if (assets > depositReduction) earnedFeesStable -= (assets - depositReduction);
      poolAvailable -= assets;
      super._withdraw(caller, receiver, owner, assets, shares);
  }
```
---

[87] **8. `AzothCDP.seize()` is permissionless — bypasses Hub liquidation flow and desyncs state**

`AzothCDP.seize` · Confidence: 87 · [agents: 3]

**Description**
`seize()` (line 183) has `nonReentrant` and `whenNotPaused` but no `onlyHub` modifier, unlike all other state-mutating CDP functions (`openDebt`, `lockCollateral`, `settleDebt`, `unlockCollateral`, `boostCollateral`). Anyone can call `seize()` directly on the CDP, bypassing the Hub's `liquidate()` flow entirely. While the function checks health factor < 1e18, direct calls mean the Hub's `_stakes` mapping is never updated, permanently desyncing Hub and CDP accounting for the liquidated user (same consequence as Finding #2 but through a different path).

**Fix**

```diff
- function seize(address user, uint256 repayAmount) external override nonReentrant whenNotPaused returns (uint256 almTaken) {
+ function seize(address user, uint256 repayAmount) external override onlyHub nonReentrant whenNotPaused returns (uint256 almTaken) {
```
---

[85] **9. `HubActions.liquidate` double-pulls stable tokens — Hub retains excess when `repayAmount` is capped**

`HubActions.liquidate` · Confidence: 85 · [agents: 3]

**Description**
`liquidate()` (line 249) pulls the full `repayAmount` of stable tokens from the liquidator to the Hub. Then it approves and calls `cdp.seize(user, repayAmount)`. Inside `LendingCore.seize()` (line 157-160), `repayAmount` is capped to `maxLiquidationCloseBps % of debt`. The CDP pulls only the capped amount from the Hub (line 176). But the Hub already pulled the full uncapped `repayAmount` from the liquidator. The excess `repayAmount - cappedAmount` stays stranded in the Hub with no refund mechanism.

**Fix**

```diff
+ // Cap repayAmount to avoid stranded tokens
+ uint256 owed = cdp.debts(user).owedStable;
+ uint256 maxRepay = owed * cdp.config().maxLiquidationCloseBps() / 10000;
+ if (repayAmount > maxRepay) repayAmount = maxRepay;
+
  stable_.safeTransferFrom(msg.sender, address(this), repayAmount);
```
---

[82] **10. Fee share BPS not validated in aggregate — `cdpFeeShareBps + protocolFeeShareBps > 10000` causes permanent revert**

`EngineCore.splitFees` · Confidence: 82 · [agents: 2]

**Description**
`AzothConfig` validates each fee BPS independently (`require(v <= 10000)`) but never checks their sum. Setting `cdpFeeShareBps=6000` and `protocolFeeShareBps=5000` passes both individual checks. In `_splitFees`, `vaultA = feeA - cdpA - treasuryA` underflows when `cdpA + treasuryA > feeA`, permanently DoS-ing `removeLiquidity`, `executeRebalance`, and `executeSwapRebalance`.

**Fix**

Add to `AzothConfig` setters:
```diff
+ require(cdpFeeShareBps + protocolFeeShareBps <= 10000, "FEE_OVERFLOW");
```
---

[80] **11. First-deposit share inflation attack — SEED_LOCK of 1000 wei is insufficient**

`AzothALM.addLiquidity` · Confidence: 80 · [agents: 7]

**Description**
The first deposit uses `minted = max(usedA, usedB)` and locks only `SEED_LOCK = 1000` wei to the dead address. For USDC (6 decimals), 1000 wei = 0.001 cents. An attacker deposits 1001 wei USDC, gets 1 share, then donates tokens directly to the ALM contract to inflate the share price. Subsequent depositors' shares round to 0 via `FullMath.mulDiv(supply, used, total)`. The attack is economically viable for low-decimal tokens.

**Fix**

```diff
- uint256 private constant SEED_LOCK = 1000;
+ uint256 private constant SEED_LOCK = 1e6;
```
Or use a virtual offset pattern similar to OpenZeppelin's ERC4626 `_decimalsOffset()`.

---

Findings List

| # | Confidence | Title |
|---|---|---|
| 1 | [97] | AzothCDP `onlyGuardian` and `onlyAdmin` modifiers are empty — anyone can pause/unpause |
| 2 | [95] | Hub `liquidate()` never updates the user's Stake — permanently desyncs Hub and CDP accounting |
| 3 | [93] | `HubActions.close()` deletes stake even with partial debt repayment — orphans bad debt in CDP |
| 4 | [92] | `unlockCollateral` skips health check when removing all collateral while debt exists |
| 5 | [91] | Any keeper can upgrade AzothALM via UUPS — compromised bot drains all funds |
| 6 | [90] | `TokenMath.toUSD`/`fromUSD` expect 8-decimal Chainlink prices but receive WAD-scaled prices |
| 7 | [88] | `AzothCDP._withdraw` underflows `poolDeposits` when users withdraw earned fees |
| 8 | [87] | `AzothCDP.seize()` is permissionless — bypasses Hub liquidation flow |
| 9 | [85] | `HubActions.liquidate` double-pulls stable — Hub retains excess on capped repayment |
| 10 | [82] | Fee share BPS not validated in aggregate — underflow DoS |
| 11 | [80] | First-deposit share inflation attack — SEED_LOCK of 1000 wei insufficient |

---

## Leads

_Vulnerability trails with concrete code smells where the full exploit path could not be completed in one analysis pass. These are not false positives — they are high-signal leads for manual review. Not scored._

- **Volatile fees permanently locked in CDP** — `AzothCDP.harvestFees` — Code smells: `drainCdpFees()` returns both `feeA` (volatile) and `feeB` (stable), but only `feeB` is accounted in `earnedFeesStable`. The volatile `feeA` tokens sit in the CDP with no sweep, swap, or accounting mechanism — permanently locked value.

- **Oracle staleness window of 24 hours is excessively permissive** — `PriceFetcher.readUSD` — Code smells: Chainlink ETH/USD heartbeat is 3600s but the staleness check allows 86,400s. Borrows, liquidations, and health factor calculations can operate on severely outdated prices during volatility.

- **CDPState sync pattern is fragile under upgrades** — `AzothCDP._cdpState` / `_syncStateToLib` — Code smells: 11-field struct at `keccak256("azoth.cdp.state")` is manually synced before/after every library call. Any future field addition that isn't mirrored in both sync functions silently drops state. View functions (`totalAssets()`) read from real storage, not the lib slot, creating potential stale reads during library execution.

- **`PriceFetcher.readUSD` panics for feeds with >18 decimals** — `PriceFetcher.readUSD` — Code smells: `10 ** (18 - feedDecimals)` underflows if `feedDecimals > 18`, causing arithmetic panic. No validation guards against misconfigured feeds.

- **Keeper-controlled arbitrary calldata to whitelisted router** — `AzothALM._executeSwap` — Code smells: `forceApprove(router, sellAmount)` then `router.call(payload)` with fully keeper-controlled payload. Compromised keeper can craft payloads to extract approved tokens through router's other functions.

- **Triple floor-rounding in liquidation seizure may make small liquidations unprofitable** — `LendingCore.seize` — Code smells: `repayUSD` (floor), `seizeUSD` (floor), `almTaken` (floor) — each rounding loses up to 1 wei, eroding the liquidation bonus on small positions and potentially leaving small bad debt positions unliquidatable.

- **`readSlots` exposes arbitrary storage to any caller** — `AzothALM.readSlots` — Code smells: view function allows reading any storage slot, exposing internal accounting state that could inform MEV/sandwich strategies on rebalance operations.

- **Token0/token1 ordering assumption in pool registration** — `AzothConfig.registerPool` — Code smells: assigns `token0 = volatile`, `token1 = stable`, but Uniswap V3 orders by address. If USDC address < WETH address, the assignment inverts and all price calculations break.

- **uint128 fee accumulators may silently overflow** — `AzothALM._splitFees` — Code smells: `cdpOwedA/B` and `treasuryOwedA/B` are uint128, incremented every rebalance/withdrawal without overflow check. Prolonged operation in high-fee pools could cause silent truncation.

- **`removeLiquidity` snapshots idle balances before fee collection** — `AzothALM.removeLiquidity` — Code smells: `_idleBalances()` is called before `_withdrawProportional` which collects and splits fees. The idle share uses stale reservation amounts (pre-`_splitFees`), potentially over-paying withdrawing LPs.

- **Bad debt socialization can underflow `poolDeposits`** — `LendingCore.seize` — Code smells: `s.poolDeposits -= badDebt` at line 196; if cumulative bad debt exceeds total deposits (possible when `earnedFeesStable` has inflated `totalAssets` without matching `poolDeposits` increases), this underflows and reverts.

---

> This review was performed by an AI assistant. AI analysis can never verify the complete absence of vulnerabilities and no guarantee of security is given. Team security reviews, bug bounty programs, and on-chain monitoring are strongly recommended. For a consultation regarding your projects' security, visit [https://www.pashov.com](https://www.pashov.com)
