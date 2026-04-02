# Entry Point Map

> Azoth Protocol | 28 entry points | 4 permissionless | 15 role-gated | 9 admin-only

---

## Protocol Flow Paths

### Setup (Admin)

`AzothConfig.initialize()` → `setTreasury()` → `setHub()` → `registerPool()` → `setKeeper()` → `setSwapRouter()`

### Supplier Flow

`[admin setup above]` → `AzothCDP.deposit()` → supplies available for borrowing

### User Flow (Leveraged LP)

`[admin setup + supplier deposit above]` → `AzothHub.open()`  ◄── pool must be live, sufficient pool liquidity
                                              ├─→ `AzothHub.topUp()` ◄── existing position required
                                              ├─→ `AzothHub.payDown()` ◄── existing debt required
                                              ├─→ `AzothHub.reduce()`
                                              └─→ `AzothHub.close()`

### Liquidation Flow (Anyone)

`[user open above]` → [price drops] → [healthFactor < 1e18] → `AzothHub.liquidate()`  ◄── position must be underwater

### Maintenance (Keeper)

`[user deposits above]` → [rebalanceCooldown passes] → [tick moves > minTickMovement] → `AzothALM.executeRebalance()`
                                                                                        └─→ `AzothALM.executeSwapRebalance()`

`[ALM earns fees]` → `AzothCDP.harvestFees()`  ◄── drains CDP fee share from ALM

### Direct LP (Anyone)

`[admin setup above]` → `AzothALM.addLiquidity()`
                         └─→ `AzothALM.removeLiquidity()`

---

## Permissionless

### `AzothALM.addLiquidity()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant, whenNotPaused |
| Caller | Anyone (User, Hub, or external integrator) |
| Parameters | maxA (user-controlled), maxB (user-controlled), minA (user-controlled), minB (user-controlled), recipient (user-controlled) |
| Call chain | `→ _pokeAll() → UniV3Pool.burn(0) × 3` `→ _totalHoldings() → EngineRanges.positionTokens()` `→ IERC20.safeTransferFrom(sender)` `→ _mint(recipient)` `→ _buildAndSetRanges() → EngineRanges.buildRanges()` `→ _deployAll() → UniV3Pool.mint() × 3` |
| State modified | totalSupply, wLower/wUpper/bLower/bUpper/lLower/lUpper (on first deposit), anchorTick, lastRebalanceAt, Uniswap V3 positions |
| Value flow | Tokens: sender → AzothALM → UniswapV3Pool |
| Reentrancy guard | yes |

### `AzothALM.removeLiquidity()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant (NOT whenNotPaused) |
| Caller | Anyone with ALM token balance |
| Parameters | burnAmount (user-controlled), minA (user-controlled), minB (user-controlled), recipient (user-controlled) |
| Call chain | `→ _idleBalances()` `→ _withdrawProportional() → UniV3Pool.burn() + collect() × 3` `→ _splitFees()` `→ _burn(sender)` `→ IERC20.safeTransfer(recipient) × 2` |
| State modified | totalSupply, treasuryOwedA/B, cdpOwedA/B, Uniswap V3 positions |
| Value flow | Tokens: AzothALM → recipient |
| Reentrancy guard | yes |

### `AzothCDP.deposit()` (ERC4626)

| Aspect | Detail |
|--------|--------|
| Visibility | public (inherited from ERC4626Upgradeable) |
| Caller | Anyone (Supplier) |
| Parameters | assets (user-controlled), receiver (user-controlled) |
| Call chain | `→ _deposit() → IERC20.safeTransferFrom() → _mint()` `→ poolDeposits += assets` `→ poolAvailable += assets` |
| State modified | poolDeposits, poolAvailable, totalSupply of vault shares, user share balance |
| Value flow | Tokens: sender → AzothCDP |
| Reentrancy guard | yes (ReentrancyGuard inherited but not applied to ERC4626 -- inherited from OZ default) |

### `AzothCDP.withdraw()` (ERC4626)

| Aspect | Detail |
|--------|--------|
| Visibility | public (inherited from ERC4626Upgradeable) |
| Caller | Anyone with vault shares |
| Parameters | assets (user-controlled), receiver (user-controlled), owner (user-controlled with allowance) |
| Call chain | `→ _withdraw()` `→ require(poolAvailable >= assets)` `→ poolDeposits -= depositReduction` `→ poolAvailable -= assets` `→ _burn() → IERC20.safeTransfer(receiver)` |
| State modified | poolDeposits, poolAvailable, earnedFeesStable (if assets > deposits), totalSupply of vault shares |
| Value flow | Tokens: AzothCDP → receiver |
| Reentrancy guard | No explicit nonReentrant on ERC4626 functions |

---

## Role-Gated

### `onlyHub` (AzothHub contract)

#### User-Facing (via Hub, nonReentrant + whenNotPaused on Hub.open only)

| Contract | Function | Parameters | State Modified | Value Flow |
|----------|----------|------------|----------------|------------|
| AzothHub | `open(poolId, volatileAmount, minALM)` | poolId (user-controlled), volatileAmount (user-controlled), minALM (user-controlled) | _stakes, poolTotalDepositsVolatile, poolUserCount, CDP debts, ALM positions | in (volatile from user) |
| AzothHub | `close(poolId, minVolatileOut)` | poolId (user-controlled), minVolatileOut (user-controlled) | _stakes, poolTotalDepositsVolatile, poolUserCount, CDP debts | out (volatile + excess stable to user) |
| AzothHub | `reduce(poolId, almToRemove, minVolatileOut)` | poolId (user-controlled), almToRemove (user-controlled) | _stakes, poolTotalDepositsVolatile, CDP debts | out (volatile + excess stable to user) |
| AzothHub | `topUp(poolId, amountA, amountB)` | poolId (user-controlled), amountA/B (user-controlled) | _stakes, CDP debts.collateralALM | in (volatile + stable from user) |
| AzothHub | `payDown(poolId, stableAmount)` | poolId (user-controlled), stableAmount (user-controlled) | _stakes, CDP debts.owedStable, pool accounting | in (stable from user) |
| AzothHub | `liquidate(poolId, user, repayAmount)` | poolId (user-controlled), user (user-controlled), repayAmount (user-controlled) | _stakes, CDP debts, pool accounting | in (stable from liquidator), out (ALM to liquidator) |

#### Hub-to-CDP Internal (onlyHub modifier on AzothCDP)

| Contract | Function | Parameters | State Modified |
|----------|----------|------------|----------------|
| AzothCDP | `openDebt(user, stableAmount)` | user (hub-provided), stableAmount (hub-provided) | debts, poolBorrowed, poolAvailable, totalOwedStable |
| AzothCDP | `lockCollateral(user, almAmount)` | user (hub-provided), almAmount (hub-provided) | debts, totalCollateralALM |
| AzothCDP | `settleDebt(user, stableAmount)` | user (hub-provided), stableAmount (hub-provided) | debts, poolBorrowed, poolAvailable, totalOwedStable |
| AzothCDP | `unlockCollateral(user, almAmount)` | user (hub-provided), almAmount (hub-provided) | debts, totalCollateralALM |
| AzothCDP | `boostCollateral(user, amtA, amtB)` | user (hub-provided), amtA/B (hub-provided) | debts, totalCollateralALM, ALM positions |
| AzothCDP | `seize(user, repayAmount)` | user (hub-provided), repayAmount (hub-provided) | debts, pool accounting, totalCollateralALM, totalOwedStable |

### `onlyKeeper`

| Contract | Function | Parameters | State Modified | Value Flow |
|----------|----------|------------|----------------|------------|
| AzothALM | `executeRebalance()` | none | wLower/wUpper/bLower/bUpper/lLower/lUpper, anchorTick, lastRebalanceAt, treasuryOwedA/B, cdpOwedA/B, Uni V3 positions | none (internal rebalance) |
| AzothALM | `executeSwapRebalance(instruction)` | instruction.router (keeper-provided), instruction.routerPayload (keeper-provided), instruction.sellAmount (keeper-provided), instruction.sellA (keeper-provided), instruction.minReceived (keeper-provided) | Same as above + swap execution | none (internal rebalance + swap) |
| AzothCDP | `harvestFees()` | none | earnedFeesStable, cdpOwedA/B on ALM | in (fees from ALM to CDP) |

### `onlyCDP`

| Contract | Function | Parameters | State Modified | Value Flow |
|----------|----------|------------|----------------|------------|
| AzothALM | `drainCdpFees()` | none | cdpOwedA, cdpOwedB | out (fees to CDP) |

### `onlyGuardian` (Hub + Keeper + Treasury)

| Contract | Function | Parameters | State Modified | Value Flow |
|----------|----------|------------|----------------|------------|
| AzothALM | `emergencyExitPool()` | none | All range vars zeroed, treasuryOwedA/B, cdpOwedA/B | none (liquidity removed from Uni V3 to ALM) |
| AzothALM | `pause()` | none | _paused | none |
| AzothCDP | `pause()` | none | _paused | none |

---

## Admin-Only

### AzothConfig (ADMIN_ROLE)

| Contract | Function | Parameters | State Modified |
|----------|----------|------------|----------------|
| AzothConfig | `registerPool(...)` | 11 params (admin-provided) | _pools, poolList, engineToPool, lendingToPool |
| AzothConfig | `setCdpFeeShareBps(v)` | v (admin-provided) | cdpFeeShareBps |
| AzothConfig | `setProtocolFeeShareBps(v)` | v (admin-provided) | protocolFeeShareBps |
| AzothConfig | `setLiquidationThresholdBps(v)` | v (admin-provided) | liquidationThresholdBps |
| AzothConfig | `setLiquidationBonusBps(v)` | v (admin-provided) | liquidationBonusBps |
| AzothConfig | `setMaxLiquidationCloseBps(v)` | v (admin-provided) | maxLiquidationCloseBps |
| AzothConfig | `setRebalanceCooldownSeconds(v)` | v (admin-provided) | rebalanceCooldownSeconds |
| AzothConfig | `setTwapWindowSeconds(v)` | v (admin-provided) | twapWindowSeconds |
| AzothConfig | `setMaxTwapDeviationTicks(v)` | v (admin-provided) | maxTwapDeviationTicks |
| AzothConfig | `setMinTickMovement(v)` | v (admin-provided) | minTickMovement |
| AzothConfig | `setMaxSwapSlippageBps(v)` | v (admin-provided) | maxSwapSlippageBps |
| AzothConfig | `setMaxUtilizationBps(v)` | v (admin-provided) | maxUtilizationBps |
| AzothConfig | `setTreasury(v)` | v (admin-provided) | treasury |
| AzothConfig | `setHub(v)` | v (admin-provided) | hub |
| AzothConfig | `setPoolLive(pid, v)` | pid, v (admin-provided) | _pools[pid].live |
| AzothConfig | `setPoolRanges(pid, wide, base, limit)` | pid, wide, base, limit (admin-provided) | _pools[pid].wideRangeTicks/baseRangeTicks/limitRangeTicks |
| AzothConfig | `setPoolWideWeight(pid, v)` | pid, v (admin-provided) | _pools[pid].wideWeightBps |
| AzothConfig | `setPoolFeeds(pid, fVol, fStab)` | pid, fVol, fStab (admin-provided) | _pools[pid].feedVolatile/feedStable |
| AzothConfig | `setKeeper(k, v)` | k, v (admin-provided) | keeper[k] |
| AzothConfig | `setSwapRouter(r, v)` | r, v (admin-provided) | swapRouter[r] |

### Other Admin Functions

| Contract | Function | Guard | State Modified |
|----------|----------|-------|----------------|
| AzothALM | `drainTreasuryFees(dest)` | onlyAdmin (Hub or Treasury) | treasuryOwedA/B |
| AzothALM | `unpause()` | onlyAdmin | _paused |
| AzothCDP | `unpause()` | onlyAdmin | _paused |
| AzothHub | `pause()` | ADMIN_ROLE | _paused |
| AzothHub | `unpause()` | ADMIN_ROLE | _paused |
| AzothConfig | `pause()` | GUARDIAN_ROLE | _paused |
| AzothConfig | `unpause()` | ADMIN_ROLE | _paused |

---

## Initialization

| Contract | Function | Guard | Notes |
|----------|----------|-------|-------|
| AzothALM | `initialize(config, poolId, name, symbol)` | initializer | Sets config, poolId, uniPool, tokens, decimals, maxUsableTick |
| AzothCDP | `initialize(config, poolId, stableToken, name, symbol)` | initializer | Sets config, poolId, stableToken (hardcoded 6 dec), engine from config |
| AzothHub | `initialize(config)` | initializer | Sets config, grants DEFAULT_ADMIN_ROLE + ADMIN_ROLE to msg.sender |
| AzothConfig | `initialize(admin)` | initializer | Grants all roles to admin, sets default parameter values |

### `uniswapV3MintCallback()` (Uniswap callback)

| Aspect | Detail |
|--------|--------|
| Visibility | external |
| Caller | Only uniPool (verified: `require(msg.sender == address(uniPool))`) |
| Parameters | owed0, owed1 (protocol-derived), data (unused) |
| State modified | none (transfers tokens to pool) |
| Value flow | AzothALM → UniswapV3Pool |
| Reentrancy guard | no (but caller is restricted to pool) |
