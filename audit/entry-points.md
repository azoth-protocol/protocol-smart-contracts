# Entry Point Map

> Azoth Protocol | 38 entry points | 6 permissionless | 18 role-gated | 14 admin-only

---

## Protocol Flow Paths

### Setup (Admin)

`AzothConfig.initialize()` -> `registerPool()` -> `setTreasury()` -> `setHub()` -> `setKeeper()` -> `setSwapRouter()`

### User Flow

`[admin setup above]` -> `AzothHub.open()` -> `topUp()`  <-- position must exist
                                                 |-> `reduce()` <-- partial exit
                                                 |-> `payDown()` <-- reduce debt
                                                 └-> `close()`  <-- full exit

### Lender Flow

`[admin setup above]` -> `AzothCDP.deposit()` -> `withdraw()`  <-- poolAvailable must cover

### Liquidation Flow

`[user has open position]` -> [price drops] -> [healthFactor < 1e18] -> `AzothHub.liquidate()`

### Maintenance (Keeper)

`[liquidity deployed]` -> [cooldown passes] -> [tick moved >= minTickMovement] -> `AzothALM.executeRebalance()`
                                                                                   └-> `executeSwapRebalance()`  <-- with token swap
`[fees accrued]` -> `AzothCDP.harvestFees()`

### Direct ALM LP (Permissionless)

`AzothALM.addLiquidity()` -> `removeLiquidity()`

---

## Permissionless

### `AzothALM.addLiquidity()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant, whenNotPaused |
| Caller | User or Vault |
| Parameters | maxA (user-controlled), maxB (user-controlled), minA (user-controlled), minB (user-controlled), recipient (user-controlled) |
| Call chain | -> AzothALMLib.drainAll() -> AzothALMLib.splitFees() -> AzothALMLib.buildAndSetRanges() -> AzothALMLib.deployAll() -> UniV3Pool.mint() |
| State modified | wLower/wUpper/bLower/bUpper/lLower/lUpper, anchorTick, lastRebalanceAt, treasuryOwed*, cdpOwed*, totalSupply |
| Value flow | Tokens: sender -> AzothALM -> Uniswap V3 Pool |
| Reentrancy guard | yes |

### `AzothALM.removeLiquidity()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant (no whenNotPaused -- withdrawals always allowed) |
| Caller | User or Vault |
| Parameters | burnAmount (user-controlled), minA (user-controlled), minB (user-controlled), recipient (user-controlled) |
| Call chain | -> AzothALMLib.computeRemoval() -> UniV3Pool.burn() -> UniV3Pool.collect() -> AzothALMLib.splitFees() |
| State modified | totalSupply (burn), treasuryOwed*, cdpOwed* |
| Value flow | Tokens: Uniswap V3 Pool -> AzothALM -> recipient |
| Reentrancy guard | yes |

### `AzothHub.open()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant, whenNotPaused |
| Caller | User |
| Parameters | poolId (user-controlled), volatileAmount (user-controlled), minALM (user-controlled) |
| Call chain | -> HubActions.open() -> WETH.safeTransferFrom() -> AzothVault.depositFor() -> AzothCDP.openDebt() -> AzothALM.addLiquidity() -> AzothCDP.lockCollateral() |
| State modified | stakes[user][poolId], poolTotalDepositsVolatile, poolUserCount, vault.totalCollateralALM, vault.totalDebtStable, cdp.poolBorrowed, cdp.poolAvailable |
| Value flow | Tokens: User -> Hub -> Vault -> AzothALM -> Uniswap V3 |
| Reentrancy guard | yes |

### `AzothHub.close()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant (no whenNotPaused) |
| Caller | User (must have existing position) |
| Parameters | poolId (user-controlled), minVolatileOut (user-controlled) |
| Call chain | -> HubActions.close() -> AzothVault.withdrawFor() -> AzothCDP.unlockCollateral() -> AzothALM.removeLiquidity() -> AzothCDP.settleDebt() |
| State modified | stakes[user][poolId] (deleted), poolTotalDepositsVolatile, poolUserCount, vault.totalCollateralALM, vault.totalDebtStable |
| Value flow | Tokens: Uniswap V3 -> AzothALM -> Vault -> Hub -> User |
| Reentrancy guard | yes |

### `AzothHub.liquidate()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant (no whenNotPaused) |
| Caller | Anyone (liquidator) |
| Parameters | poolId (user-controlled), user (user-controlled), repayAmount (user-controlled) |
| Call chain | -> HubActions.liquidate() -> USDC.safeTransferFrom(liquidator) -> AzothVault.liquidateFor() -> AzothCDP.seize() |
| State modified | debts[user], totalCollateralALM, totalOwedStable, poolBorrowed, poolAvailable, stakes[user].vaultShares |
| Value flow | Tokens: Liquidator sends USDC -> CDP; CDP sends ALM tokens -> Liquidator |
| Reentrancy guard | yes |

### `AzothCDP.deposit()` / `AzothCDP.withdraw()`

| Aspect | Detail |
|--------|--------|
| Visibility | external (inherited ERC4626) |
| Caller | Lender (anyone) |
| Parameters | assets/shares (user-controlled), receiver (user-controlled) |
| Call chain | -> ERC4626._deposit/_withdraw -> poolDeposits/poolAvailable tracking |
| State modified | poolDeposits, poolAvailable, earnedFeesStable (on withdraw), earnedFeesVolatile (on withdraw) |
| Value flow | deposit: USDC -> CDP; withdraw: CDP -> Lender (USDC + proportional volatile fees) |
| Reentrancy guard | no (ERC4626 inherited, no nonReentrant) |

---

## Role-Gated

### `Keeper`

#### `AzothALM.executeRebalance()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant, onlyKeeper |
| Caller | Keeper bot |
| Parameters | none |
| Call chain | -> AzothALMLib.executeRebalance() -> _validatePreconditions() -> _drainAll() -> _splitFees() -> buildRanges() -> _deployAll() -> UniV3Pool.mint/burn/collect |
| State modified | wLower/wUpper/bLower/bUpper/lLower/lUpper, anchorTick, lastRebalanceAt, treasuryOwed*, cdpOwed* |
| Value flow | none (internal rebalance) |
| Reentrancy guard | yes |

#### `AzothALM.executeSwapRebalance()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, nonReentrant, onlyKeeper |
| Caller | Keeper bot |
| Parameters | instruction.sellA (keeper-provided), instruction.sellAmount (keeper-provided), instruction.router (keeper-provided, must be whitelisted), instruction.routerPayload (keeper-provided), instruction.minReceived (keeper-provided) |
| Call chain | -> AzothALMLib.executeSwapRebalance() -> _validatePreconditions() -> _drainAll() -> _splitFees() -> _executeSwap(router.call(payload)) -> buildRanges() -> _deployAll() -> _checkTwapDeviation() |
| State modified | Same as executeRebalance + token balances via swap |
| Value flow | Token A <-> Token B (internal swap via external router) |
| Reentrancy guard | yes |

#### `AzothCDP.harvestFees()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyKeeper, nonReentrant |
| Caller | Keeper bot |
| Parameters | none |
| Call chain | -> AzothALM.drainCdpFees() -> tokenA/tokenB.safeTransfer |
| State modified | AzothALM.cdpOwedA/cdpOwedB (zeroed), AzothCDP.earnedFeesStable, earnedFeesVolatile |
| Value flow | Tokens: AzothALM -> AzothCDP (harvested fees) |
| Reentrancy guard | yes |

### `onlyHub`

#### `AzothVault.depositFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant, whenNotPaused |
| Caller | AzothHub |
| Parameters | user (protocol-derived), volatileAmount (protocol-derived), minShares (user-controlled via Hub) |
| Call chain | -> AzothVaultLib.checkTwapGuard() -> AzothVaultLib.deposit() -> AzothCDP.openDebt() -> AzothALM.addLiquidity() -> AzothCDP.lockCollateral() |
| State modified | totalCollateralALM, totalDebtStable, totalDepositedVolatile, vault share totalSupply |
| Value flow | Tokens: Vault -> CDP (borrow), Vault -> ALM (deposit) |
| Reentrancy guard | yes |

#### `AzothVault.withdrawFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant |
| Caller | AzothHub |
| Parameters | user (protocol-derived), shares (protocol-derived), minVolatileOut (user-controlled via Hub) |
| Call chain | -> AzothVaultLib.checkTwapGuard() -> AzothVaultLib.withdraw() -> AzothCDP.unlockCollateral() -> AzothALM.removeLiquidity() -> _swapVolatileForDebt() -> AzothCDP.settleDebt() |
| State modified | totalCollateralALM, totalDebtStable, totalDepositedVolatile, vault share totalSupply |
| Value flow | Tokens: ALM -> Vault (liquidity), Vault -> Hub (volatile tokens) |
| Reentrancy guard | yes |

#### `AzothVault.reduceFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant |
| Caller | AzothHub |
| Parameters | user (protocol-derived), shares (protocol-derived), minVolatileOut (user-controlled) |
| State modified | same as withdrawFor |
| Value flow | same as withdrawFor |
| Reentrancy guard | yes |

#### `AzothVault.topUpFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant, whenNotPaused |
| Caller | AzothHub |
| Parameters | user (protocol-derived), volatileAmount (protocol-derived), stableAmount (protocol-derived) |
| Call chain | -> AzothVaultLib.topUp() -> AzothALM.addLiquidity() -> AzothCDP.lockCollateral() |
| State modified | totalCollateralALM |
| Value flow | Tokens: Vault -> ALM (additional liquidity) |
| Reentrancy guard | yes |

#### `AzothVault.payDownFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant |
| Caller | AzothHub |
| Parameters | user (protocol-derived), stableAmount (protocol-derived) |
| Call chain | -> AzothVaultLib.payDown() -> AzothCDP.settleDebt() |
| State modified | totalDebtStable |
| Value flow | Tokens: Vault -> CDP (debt repayment) |
| Reentrancy guard | yes |

#### `AzothVault.liquidateFor()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHub, nonReentrant |
| Caller | AzothHub |
| Parameters | user (protocol-derived), liquidator (protocol-derived), repayAmount (user-controlled via Hub) |
| Call chain | -> AzothVaultLib.liquidate() -> AzothCDP.seize() |
| State modified | totalCollateralALM, totalDebtStable |
| Value flow | Tokens: CDP sends ALM -> Vault -> liquidator |
| Reentrancy guard | yes |

### `onlyHubOrVault`

#### `AzothCDP.openDebt()` / `settleDebt()` / `lockCollateral()` / `unlockCollateral()` / `boostCollateral()` / `seize()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyHubOrVault, nonReentrant, whenNotPaused |
| Caller | AzothHub or AzothVault |
| State modified | debts mapping, poolBorrowed, poolAvailable, totalCollateralALM, totalOwedStable |
| Reentrancy guard | yes |

### `onlyCDP`

#### `AzothALM.drainCdpFees()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyCDP |
| Caller | AzothCDP (lending contract for the pool) |
| State modified | cdpOwedA, cdpOwedB (zeroed) |
| Value flow | Tokens: AzothALM -> AzothCDP |
| Reentrancy guard | no |

### `onlyGuardian`

#### `AzothALM.emergencyExitPool()`

| Aspect | Detail |
|--------|--------|
| Visibility | external, onlyGuardian |
| Caller | Treasury address |
| Call chain | -> AzothALMLib.drainAll() -> AzothALMLib.splitFees() -> zero all range boundaries |
| State modified | All range boundaries set to 0, treasuryOwed*, cdpOwed* |
| Value flow | Tokens: Uniswap V3 Pool -> AzothALM (all liquidity withdrawn) |
| Reentrancy guard | no |

---

## Admin-Only

| Contract | Function | Parameters | State Modified |
|----------|----------|------------|----------------|
| AzothConfig | `registerPool()` | RegisterPoolParams (all admin-provided) | _pools mapping, poolList, engineToPool, lendingToPool |
| AzothConfig | `setCdpFeeShareBps()` | uint16 v | cdpFeeShareBps |
| AzothConfig | `setProtocolFeeShareBps()` | uint16 v | protocolFeeShareBps |
| AzothConfig | `setLiquidationThresholdBps()` | uint24 v | liquidationThresholdBps |
| AzothConfig | `setLiquidationBonusBps()` | uint16 v | liquidationBonusBps |
| AzothConfig | `setMaxLiquidationCloseBps()` | uint16 v | maxLiquidationCloseBps |
| AzothConfig | `setRebalanceCooldownSeconds()` | uint32 v | rebalanceCooldownSeconds |
| AzothConfig | `setTwapWindowSeconds()` | uint32 v | twapWindowSeconds |
| AzothConfig | `setMaxTwapDeviationTicks()` | int24 v | maxTwapDeviationTicks |
| AzothConfig | `setMinTickMovement()` | int24 v | minTickMovement |
| AzothConfig | `setMaxSwapSlippageBps()` | uint24 v | maxSwapSlippageBps |
| AzothConfig | `setMaxUtilizationBps()` | uint24 v | maxUtilizationBps |
| AzothConfig | `setTreasury()` | address v | treasury |
| AzothConfig | `setHub()` | address v | hub |
| AzothConfig | `setPoolLive()` | bytes32 pid, bool v | _pools[pid].live |
| AzothConfig | `setPoolRanges()` | bytes32 pid, int24 wide/base/limit | _pools[pid].wideRangeTicks/baseRangeTicks/limitRangeTicks |
| AzothConfig | `setPoolWideWeight()` | bytes32 pid, uint24 v | _pools[pid].wideWeightBps |
| AzothConfig | `setPoolFeeds()` | bytes32 pid, address fVol/fStab | _pools[pid].feedVolatile/feedStable |
| AzothConfig | `setPoolVault()` | bytes32 pid, address v | _pools[pid].vault |
| AzothConfig | `setPoolViewers()` | bytes32 pid, address ev/lv | _pools[pid].engineViewer/lendingViewer |
| AzothConfig | `setKeeper()` | address k, bool v | keeper mapping |
| AzothConfig | `setSwapRouter()` | address r, bool v | swapRouter mapping |
| AzothVault | `setSwapRouter()` | address _router | swapRouter (internal msg.sender == treasury check) |
| AzothALM | `drainTreasuryFees()` | address dest | treasuryOwedA/B zeroed |
| AzothHub | `pause()` / `unpause()` | none | paused state (onlyRole ADMIN_ROLE) |
| AzothConfig | `pause()` / `unpause()` | none | paused state (GUARDIAN_ROLE / ADMIN_ROLE) |
| AzothALM | `pause()` / `unpause()` | none | paused state (onlyGuardian / onlyAdmin) |
| AzothVault | `pause()` / `unpause()` | none | paused state (treasury or keeper / treasury) |
| AzothCDP | `pause()` / `unpause()` | none | paused state (onlyGuardian / onlyAdmin) |

---

## Initialization

| Contract | Function | Access | Key Actions |
|----------|----------|--------|-------------|
| AzothALM | `initialize()` | initializer | Sets config, poolId, uniPool, tokens, decimals, maxUsableTick, seedLock |
| AzothVault | `initialize()` | initializer | Sets config, poolId, engine, cdp, tokens, decimals, seedLock |
| AzothCDP | `initialize()` | initializer | Sets config, poolId, stableToken, stableDecimals, engine |
| AzothHub | `initialize()` | initializer | Sets config, grants DEFAULT_ADMIN_ROLE and ADMIN_ROLE to deployer |
| AzothConfig | `initialize()` | initializer | Sets all roles to admin, sets default parameters |
