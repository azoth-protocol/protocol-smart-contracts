# Azoth Protocol — Technical Architecture v2

> Leveraged ALM + CDP for Uniswap V3 Concentrated Liquidity on Arbitrum
> Solidity 0.8.26 · UUPS Upgradeable · Foundry

---

## Table of Contents

1. [System Overview](#1-system-overview)
2. [Contract Map & File Structure](#2-contract-map--file-structure)
3. [AzothConfig — Singleton Registry](#3-azothconfig--singleton-registry)
4. [AzothALM — Liquidity Engine](#4-azothalm--liquidity-engine)
5. [AzothCDP — Lending Facility](#5-azothcdp--lending-facility)
6. [AzothHub — Singleton Router](#6-azothhub--singleton-router)
7. [AzothLens — Frontend Data Layer](#7-azothlens--frontend-data-layer)
8. [Pricing Formulas](#8-pricing-formulas)
9. [Tick Arithmetic & Range Geometry](#9-tick-arithmetic--range-geometry)
10. [Decimal Normalization](#10-decimal-normalization)
11. [User Flows — Deposit, Withdraw, Collateral, Repay](#11-user-flows)
12. [Rebalance Engine — Passive & Active](#12-rebalance-engine)
13. [Liquidation System](#13-liquidation-system)
14. [Events Catalogue](#14-events-catalogue)
15. [Upgradeability & Storage Discipline](#15-upgradeability--storage-discipline)
16. [Access Control Matrix](#16-access-control-matrix)
17. [External Addresses & Fork Config](#17-external-addresses--fork-config)
18. [Library Architecture & Bytecode Strategy](#18-library-architecture--bytecode-strategy)
19. [Testing Plan](#19-testing-plan)

---

## 1. System Overview

Azoth Protocol enables **2x leveraged** concentrated liquidity provision on Uniswap V3.
A user deposits 1 volatile token (e.g. WETH worth $3000), the protocol borrows an equal dollar
amount of stablecoins ($3000 USDC) from a CDP lending pool, then deploys the combined $6000
across three optimized Uniswap V3 ranges. This doubles the user's fee-earning capital.

### Fixed 2x Leverage

Every position uses exactly 2x leverage. This keeps the math clean:

```
deposit      = X token0 (worth $V)
borrow       = $V of stableToken from CDP
totalDeploy  = $2V into ALM → Uniswap V3

initialCollateralRatio = 2V / V = 200%

No user-selectable leverage. No leverage parameter storage.
```

### Two Participant Types

| Participant | Deposits | Gets | Earns | Risk |
|---|---|---|---|---|
| LP depositor | WETH | Position tracked in Hub | 90% of 2x trading fees | 2x impermanent loss |
| Stability supplier | USDC | CDP shares (ERC4626) | 10% of trading fees | Protected by 200% collateral |

### Value Lifecycle

```
                   DEPOSIT PHASE                          FEE PHASE
                   ───────────                            ─────────
User(WETH)                                    Uniswap V3 Pool
    │                                              │
    ▼                                              │ trading fees accrue
  AzothHub ──borrow USDC──► AzothCDP              │
    │                           │                  ▼
    │◄──────── USDC ────────────┘            On rebalance:
    │                                         ALM collects fees
    ▼                                              │
  AzothALM.addLiquidity(WETH + USDC)        ┌────┴────┐
    │                                         90%      10%
    ▼                                         │         │
  Uniswap V3 Pool                            stays    sent to
  (3 ranges: wide, base, limit)             in ALM    CDP
                                              │         │
  ALM tokens → posted as                    LP gets   USDC suppliers
  collateral in CDP                         richer    get richer
```

---

## 2. Contract Map & File Structure

### File Tree

```
src/
├── core/
│   ├── engine/
│   │   ├── AzothALM.sol                  # Liquidity engine — thin shell, write-only
│   │   ├── libs/
│   │   │   ├── EngineCore.sol            # External lib: deposit, withdraw, mintLiq, burnLiq
│   │   │   ├── EngineRebalancer.sol      # External lib: passive/active rebalance logic
│   │   │   └── EngineRanges.sol          # External lib: tick math, range geometry, fee math
│   │   └── EngineViewer.sol              # Standalone: all ALM read functions
│   │
│   ├── lending/
│   │   ├── AzothCDP.sol                  # Lending pool — ERC4626 for USDC + debt tracking
│   │   ├── libs/
│   │   │   ├── LendingCore.sol           # External lib: borrow, repay, collateral, liquidate
│   │   │   └── LendingAccounting.sol     # External lib: share price, fee revenue, health
│   │   └── LendingViewer.sol             # Standalone: all CDP read functions
│   │
│   ├── hub/
│   │   ├── AzothHub.sol                  # Singleton router — all user interactions
│   │   ├── libs/
│   │   │   └── HubActions.sol            # External lib: deposit, withdraw, addCollateral, repay
│   │   └── HubViewer.sol                 # Standalone: user position reads
│   │
│   └── registry/
│       └── AzothConfig.sol               # Singleton: all addresses, params, pool registry
│
├── periphery/
│   └── AzothLens.sol                     # Aggregated reads for frontend
│
├── interfaces/
│   ├── IAzothALM.sol
│   ├── IAzothCDP.sol
│   ├── IAzothHub.sol
│   ├── IAzothConfig.sol
│   ├── IAzothLens.sol
│   ├── IEngineViewer.sol
│   ├── ILendingViewer.sol
│   └── IHubViewer.sol
│
└── libraries/
    ├── TokenMath.sol                     # Decimal normalization, USD conversion
    ├── PriceFetcher.sol                  # Chainlink + TWAP wrapper
    └── UniV3Math.sol                     # Position amounts, liquidity, fee growth
```

### Architecture Constraints

- **Main contracts** (AzothALM, AzothCDP, AzothHub): contain ONLY write functions + modifiers
- **Viewer contracts** (EngineViewer, LendingViewer, HubViewer): contain ONLY read functions
- **Library contracts** (EngineCore, LendingCore, etc.): contain ALL business logic as `external` functions
- **AzothLens**: aggregates Viewer contracts into frontend-ready structs
- **AzothConfig**: single source for every tunable parameter and address

### Dependency Direction

```
AzothConfig ◄── everything reads from here
     ▲
     │
AzothHub ──calls──► AzothCDP ──calls──► AzothALM ──calls──► Uniswap V3 Pool
     │                  │                    │
     ▼                  ▼                    ▼
HubViewer          LendingViewer        EngineViewer
     │                  │                    │
     └──────────────────┼────────────────────┘
                        ▼
                    AzothLens (reads all viewers)
```

---

## 3. AzothConfig — Singleton Registry

One contract stores every protocol parameter and address. Setter functions are gated by roles.
All other contracts hold an immutable reference to AzothConfig and read from it.

### State

```solidity
contract AzothConfig is UUPSUpgradeable, AccessControlUpgradeable, PausableUpgradeable {

    // ─── Global parameters ────────────────────────────────────────
    uint16 public cdpFeeShareBps;                // 1000 = 10% of trading fees → CDP
    uint16 public protocolFeeShareBps;           // treasury cut from trading fees
    uint24 public liquidationThresholdBps;       // 12000 = 120%, position liquidatable below this
    uint16 public liquidationBonusBps;           // 500 = 5% bonus for liquidators
    uint16 public maxLiquidationCloseBps;        // 5000 = 50% of debt per liquidation tx
    uint32 public rebalanceCooldownSeconds;      // seconds between rebalances
    uint32 public twapWindowSeconds;             // TWAP observation window
    int24  public maxTwapDeviationTicks;         // max spot-vs-TWAP gap
    int24  public minTickMovement;               // min price move to trigger rebalance
    uint24 public maxSwapSlippageBps;            // active rebalance slippage cap
    uint24 public maxUtilizationBps;             // CDP max utilization (e.g. 9000 = 90%)
    address public treasury;
    address public hub;                          // AzothHub singleton address

    // ─── Per-pool registry ────────────────────────────────────────
    struct PoolEntry {
        address engine;              // AzothALM proxy
        address lending;             // AzothCDP proxy
        address engineViewer;        // EngineViewer (immutable)
        address lendingViewer;       // LendingViewer (immutable)
        address uniPool;             // Uniswap V3 pool
        address volatile;            // token0 (e.g. WETH) — always the non-stable
        address stable;              // token1 (e.g. USDC) — always the stable
        address feedVolatile;        // Chainlink feed for volatile token
        address feedStable;          // Chainlink feed for stable token
        uint8   decimalsVolatile;    // fetched on registration
        uint8   decimalsStable;      // fetched on registration
        int24   tickSpacing;         // from pool (10 for 0.05%)
        int24   wideRangeTicks;      // ±70% ≈ 5310 ticks for 0.05%
        int24   baseRangeTicks;      // ±30% ≈ 2630 ticks for 0.05%
        int24   limitRangeTicks;     // ± 5% ≈  490 ticks for 0.05%
        uint24  wideWeightBps;       // portion of liquidity in wide (e.g. 3000 = 30%)
        bool    live;                // accepting deposits
    }

    mapping(bytes32 => PoolEntry) internal _pools;   // poolId → entry
    bytes32[] public poolList;                        // all poolIds in order
    mapping(address => bytes32) public engineToPool;  // reverse: engine → poolId
    mapping(address => bytes32) public lendingToPool; // reverse: lending → poolId

    // ─── Keeper / swapper whitelists ──────────────────────────────
    mapping(address => bool) public keeper;
    mapping(address => bool) public swapRouter;

    uint256[35] private __gap;
}
```

### Pool Registration

```solidity
function registerPool(
    address uniPool,
    address engine,
    address lending,
    address engineViewer,
    address lendingViewer,
    address feedVolatile,
    address feedStable,
    int24 wideRangeTicks,
    int24 baseRangeTicks,
    int24 limitRangeTicks,
    uint24 wideWeightBps
) external onlyRole(ADMIN_ROLE) returns (bytes32 poolId) {
    poolId = keccak256(abi.encodePacked(uniPool));

    address tok0 = IUniswapV3Pool(uniPool).token0();
    address tok1 = IUniswapV3Pool(uniPool).token1();
    int24 spacing = IUniswapV3Pool(uniPool).tickSpacing();

    // Automatically fetch decimals
    uint8 dec0 = IERC20Metadata(tok0).decimals();
    uint8 dec1 = IERC20Metadata(tok1).decimals();

    // Validate thresholds are multiples of tickSpacing
    require(wideRangeTicks % spacing == 0, "Wide: tick align");
    require(baseRangeTicks % spacing == 0, "Base: tick align");
    require(limitRangeTicks % spacing == 0, "Limit: tick align");
    require(wideRangeTicks > baseRangeTicks, "Wide > Base");
    require(baseRangeTicks > limitRangeTicks, "Base > Limit");

    // Store pool configuration (decimals auto-detected)
    _pools[poolId] = PoolEntry({ ... });

    poolList.push(poolId);
    engineToPool[engine] = poolId;
    lendingToPool[lending] = poolId;

    emit PoolRegistered(poolId, uniPool, engine, lending, tok0, tok1);
}
```

### Setter Functions

```solidity
function setCdpFeeShareBps(uint16 v) external onlyRole(ADMIN_ROLE);
function setProtocolFeeShareBps(uint16 v) external onlyRole(ADMIN_ROLE);
function setLiquidationThresholdBps(uint24 v) external onlyRole(ADMIN_ROLE);
function setLiquidationBonusBps(uint16 v) external onlyRole(ADMIN_ROLE);
function setMaxLiquidationCloseBps(uint16 v) external onlyRole(ADMIN_ROLE);
function setRebalanceCooldownSeconds(uint32 v) external onlyRole(ADMIN_ROLE);
function setTwapWindowSeconds(uint32 v) external onlyRole(ADMIN_ROLE);
function setMaxTwapDeviationTicks(int24 v) external onlyRole(ADMIN_ROLE);
function setMinTickMovement(int24 v) external onlyRole(ADMIN_ROLE);
function setMaxSwapSlippageBps(uint24 v) external onlyRole(ADMIN_ROLE);
function setMaxUtilizationBps(uint24 v) external onlyRole(ADMIN_ROLE);
function setTreasury(address v) external onlyRole(ADMIN_ROLE);
function setHub(address v) external onlyRole(ADMIN_ROLE);
function setPoolLive(bytes32 pid, bool v) external onlyRole(ADMIN_ROLE);
function setPoolRanges(bytes32 pid, int24 wide, int24 base, int24 limit) external onlyRole(ADMIN_ROLE);
function setPoolWideWeight(bytes32 pid, uint24 v) external onlyRole(ADMIN_ROLE);
function setPoolFeeds(bytes32 pid, address fVol, address fStab) external onlyRole(ADMIN_ROLE);
function setKeeper(address k, bool v) external onlyRole(ADMIN_ROLE);
function setSwapRouter(address r, bool v) external onlyRole(ADMIN_ROLE);

// ─── Read functions ──────────────────────────────────────────
function getPool(bytes32 pid) external view returns (PoolEntry memory);
function getPoolCount() external view returns (uint256);
function getPoolIdAt(uint256 index) external view returns (bytes32);
function getAllPoolIds() external view returns (bytes32[] memory);
function isPoolLive(bytes32 pid) external view returns (bool);
```

---

## 4. AzothALM — Liquidity Engine

### Purpose

Manages three Uniswap V3 concentrated liquidity ranges (wide, base, limit) for a single pool.
Mints/burns ALM tokens (ERC20) proportional to deposited value. Collects trading fees and
splits them between LP holders, CDP, and protocol treasury.

**No single-sided deposit. No single-sided withdraw.** Every operation goes through
the standard two-token proportional path.

### Storage (EIP-7201 namespaced)

```solidity
struct AzothALMState {
    IAzothConfig config;
    bytes32 poolId;

    IUniswapV3Pool uniPool;
    IERC20 tokenA;                   // volatile (WETH)
    IERC20 tokenB;                   // stable   (USDC)
    uint8 decimalsA;
    uint8 decimalsB;
    int24 maxUsableTick;             // (MAX_TICK / tickSpacing) * tickSpacing

    // ── Active range boundaries ────────────────────────
    int24 wLower;  int24 wUpper;     // wide
    int24 bLower;  int24 bUpper;     // base
    int24 lLower;  int24 lUpper;     // limit

    // ── Rebalance tracking ─────────────────────────────
    int24 anchorTick;                // tick at last rebalance
    uint48 lastRebalanceAt;          // timestamp

    // ── Accrued fee buckets (not yet collected) ────────
    uint128 treasuryOwedA;  uint128 treasuryOwedB;
    uint128 cdpOwedA;       uint128 cdpOwedB;

    // ── Caps ───────────────────────────────────────────
    uint256 supplyCap;

    uint256[25] __gap;
}
```

### Write Functions (shell — delegates to libraries)

```solidity
contract AzothALM is
    ERC20Upgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable,
    PausableUpgradeable,
    IUniswapV3MintCallback
{
    using EngineCore for AzothALMState;
    using EngineRebalancer for AzothALMState;

    // ── Liquidity operations ──────────────────────────────────

    function addLiquidity(
        uint256 maxA, uint256 maxB,
        uint256 minA, uint256 minB,
        address recipient
    ) external nonReentrant whenNotPaused
      returns (uint256 minted, uint256 usedA, uint256 usedB);

    function removeLiquidity(
        uint256 burnAmount,
        uint256 minA, uint256 minB,
        address recipient
    ) external nonReentrant returns (uint256 gotA, uint256 gotB);

    // ── Rebalance ─────────────────────────────────────────────

    function executeRebalance() external nonReentrant onlyKeeper;

    function executeSwapRebalance(
        EngineRebalancer.SwapInstruction calldata instruction
    ) external nonReentrant onlyKeeper;

    // ── Fee collection ────────────────────────────────────────

    function drainCdpFees() external onlyCDP returns (uint256 feeA, uint256 feeB);
    function drainTreasuryFees(address dest) external onlyAdmin returns (uint256 feeA, uint256 feeB);

    // ── Emergency ─────────────────────────────────────────────

    function emergencyExitPool() external onlyGuardian;

    // ── Uniswap callback + storage read for Viewer ────────────

    function uniswapV3MintCallback(uint256 owed0, uint256 owed1, bytes calldata) external override;
    function readSlots(bytes32[] calldata slots) external view returns (bytes32[] memory);
}
```

### EngineCore Library — Deposit & Withdraw Logic

```solidity
library EngineCore {

    uint256 constant SEED_LOCK = 1000;

    function addLiquidity(
        AzothALMState storage s,
        uint256 maxA, uint256 maxB,
        uint256 minA, uint256 minB,
        address recipient,
        uint256 currentSupply
    ) external returns (uint256 minted, uint256 usedA, uint256 usedB) {
        // 1. Poke all 3 positions (burn(0) to sync fee accumulators)
        // 2. Read totalHoldings across ranges + idle
        // 3. Calculate proportional amounts and shares
        //    First deposit: minted = max(usedA, usedB) - SEED_LOCK
        //    Subsequent: proportional to existing holdings
        // 4. Pull tokens, mint proportional liquidity into each range
        // 5. Mint ALM tokens to recipient
        // 6. Check supply cap
    }

    function removeLiquidity(
        AzothALMState storage s,
        uint256 burnAmount,
        uint256 minA, uint256 minB,
        address recipient,
        uint256 currentSupply
    ) external returns (uint256 gotA, uint256 gotB) {
        // 1. Burn ALM tokens from msg.sender
        // 2. Proportional share of idle balance
        // 3. For each range: burn proportional liquidity, collect tokens + fees
        //    Split fees: treasury / CDP / vault
        // 4. Verify minimums
        // 5. Transfer tokens to recipient
    }
}
```

### EngineRebalancer Library

```solidity
library EngineRebalancer {

    struct SwapInstruction {
        bool sellA;
        uint256 sellAmount;
        address router;
        bytes routerPayload;
        uint256 minReceived;
    }

    function executeRebalance(AzothALMState storage s, uint256 currentSupply) external {
        // 1. Validate preconditions (cooldown, tick move, TWAP)
        // 2. Drain all 3 ranges → collect tokens + split fees
        // 3. Compute new ranges from current tick
        // 4. Deploy: wide (weighted), base (max), limit (remaining)
        // 5. Update anchor tick and timestamp
    }

    function executeSwapRebalance(
        AzothALMState storage s,
        SwapInstruction calldata ix,
        uint256 currentSupply
    ) external {
        // 1. TWAP check → drain all → deploy wide + base
        // 2. External swap through whitelisted router
        // 3. Verify slippage + ratio bounds via oracle
        // 4. Drain wide + base → redeploy all 3 ranges balanced
        // 5. Final TWAP check
    }
}
```

### EngineRanges Library — Tick Math & Fee Computation

```solidity
library EngineRanges {

    function positionTokens(
        IUniswapV3Pool pool, int24 lower, int24 upper,
        uint128 liquidity, bool roundUp
    ) external view returns (uint256 amountA, uint256 amountB);

    function maxLiquidityFromTokens(
        int24 lower, int24 upper,
        uint256 availA, uint256 availB, uint160 sqrtPriceX96
    ) external pure returns (uint128);

    function buildRanges(
        int24 currentTick, int24 tickSpacing,
        int24 wideRange, int24 baseRange, int24 limitRange, int24 maxTick
    ) external pure returns (
        int24 wL, int24 wU, int24 bL, int24 bU,
        int24 bidL, int24 bidU, int24 askL, int24 askU
    );

    function pendingFees(
        IUniswapV3Pool pool, address owner, int24 lower, int24 upper
    ) external view returns (uint128 feeA, uint128 feeB);

    function _alignDown(int24 tick, int24 spacing) internal pure returns (int24);
    function _clamp(int24 tick, int24 maxTick) internal pure returns (int24);
}
```

### EngineViewer — All ALM Read Functions

```solidity
contract EngineViewer is IEngineViewer {

    IAzothALM public immutable engine;
    IUniswapV3Pool public immutable uniPool;
    IAzothConfig public immutable config;

    // ── Token balances ──────────────────────────────────────────
    function totalHoldings(bool roundUp) external view returns (uint256 totalA, uint256 totalB);
    function idleBalanceA() external view returns (uint256);
    function idleBalanceB() external view returns (uint256);
    function rangeHoldings(int24 lower, int24 upper, bool roundUp) external view returns (uint256, uint256);

    // ── Position info ───────────────────────────────────────────
    function activeRanges() external view returns (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU);
    function rangeLiquidities() external view returns (uint128 wideLiq, uint128 baseLiq, uint128 limitLiq);
    function currentTick() external view returns (int24);
    function currentSqrtPrice() external view returns (uint160);

    // ── ALM token pricing ───────────────────────────────────────
    function tokenPriceUSD() external view returns (uint256);
    function tokenPriceInA() external view returns (uint256);
    function tokenPriceInB() external view returns (uint256);
    function totalValueUSD() external view returns (uint256);
    function totalMinted() external view returns (uint256);

    // ── Fee info ────────────────────────────────────────────────
    function grossPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function cdpPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function treasuryPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function vaultPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function cdpOwedFees() external view returns (uint128 owedA, uint128 owedB);
    function treasuryOwedFees() external view returns (uint128 owedA, uint128 owedB);

    // ── Rebalance state ─────────────────────────────────────────
    function anchorTick() external view returns (int24);
    function lastRebalanceTimestamp() external view returns (uint48);
    function cooldownRemaining() external view returns (uint256);
    function isRebalanceReady() external view returns (bool ready, string memory reason);
    function twapTick() external view returns (int24);

    // ── Deposit preview ─────────────────────────────────────────
    function previewDeposit(uint256 maxA, uint256 maxB) external view returns (uint256 willMint, uint256 willUseA, uint256 willUseB);
    function previewWithdraw(uint256 burnAmount) external view returns (uint256 willGetA, uint256 willGetB);
    function depositRatio() external view returns (uint256 bPerA);
}
```

---

## 5. AzothCDP — Lending Facility

### Purpose

ERC4626 vault for USDC suppliers. Manages borrowing by AzothHub, collateral tracking
(ALM tokens), liquidations, and fee revenue distribution.

### Storage

```solidity
struct AzothCDPState {
    IAzothConfig config;
    bytes32 poolId;
    IAzothALM engine;
    IERC20 stableToken;
    uint8 stableDecimals;

    uint256 poolDeposits;            // total USDC from suppliers
    uint256 poolBorrowed;            // total USDC lent out
    uint256 poolAvailable;           // poolDeposits - poolBorrowed
    uint256 earnedFeesStable;        // harvested CDP fees in USDC

    struct DebtEntry {
        uint256 collateralALM;
        uint256 owedStable;
    }
    mapping(address => DebtEntry) public debts;

    uint256 totalCollateralALM;
    uint256 totalOwedStable;

    uint256[25] __gap;
}
```

### Write Functions (shell)

```solidity
contract AzothCDP is ERC4626Upgradeable, ReentrancyGuardUpgradeable, UUPSUpgradeable, PausableUpgradeable {
    using LendingCore for AzothCDPState;

    // ERC4626 override (only view on the main contract because ERC4626 requires it)
    function totalAssets() public view override returns (uint256);

    // ── Hub-only interface ────────────────────────────────────
    function openDebt(address user, uint256 stableAmount) external onlyHub;
    function lockCollateral(address user, uint256 almAmount) external onlyHub;
    function settleDebt(address user, uint256 stableAmount) external onlyHub;
    function unlockCollateral(address user, uint256 almAmount) external onlyHub;
    function boostCollateral(address user, uint256 amtA, uint256 amtB) external onlyHub returns (uint256 almMinted);

    // ── Liquidation (anyone) ──────────────────────────────────
    function seize(address user, uint256 repayAmount) external nonReentrant returns (uint256 almTaken);

    // ── Fee collection (keeper) ───────────────────────────────
    function harvestFees() external onlyKeeper;

    // ── Emergency ─────────────────────────────────────────────
    function pause() external onlyGuardian;
    function unpause() external onlyAdmin;
}
```

### LendingViewer — All CDP Read Functions

```solidity
contract LendingViewer is ILendingViewer {

    // ── Share pricing ──────────────────────────────────────
    function sharePrice() external view returns (uint256);
    function poolTotalAssets() external view returns (uint256);

    // ── Pool state ─────────────────────────────────────────
    function availableToBorrow() external view returns (uint256);
    function utilizationBps() external view returns (uint256);
    function totalSupplied() external view returns (uint256);
    function totalBorrowed() external view returns (uint256);
    function totalCollateral() external view returns (uint256);
    function totalCollateralValueUSD() external view returns (uint256);
    function cumulativeFeesEarned() external view returns (uint256);
    function unharvestableFees() external view returns (uint256 valueA, uint256 valueB, uint256 valueUSD);
    function activeDebtCount() external view returns (uint256);

    // ── Per-user (supplier) ────────────────────────────────
    function previewRedeem(uint256 shares) external view returns (uint256 usdc);
    function previewSupply(uint256 usdc) external view returns (uint256 shares);

    // ── Per-user (borrower) ────────────────────────────────
    function debtPosition(address user) external view returns (
        uint256 collateralALM, uint256 collateralValueUSD,
        uint256 owedStable, uint256 owedValueUSD,
        uint256 collateralRatioBps, uint256 healthFactor, bool liquidatable
    );
    function liquidationTriggerPrice(address user) external view returns (uint256 priceUSD);
    function maxRepayableForLiquidation(address user) external view returns (uint256);
    function borrowerEquityUSD(address user) external view returns (uint256);
    function borrowerEquityInVolatile(address user) external view returns (uint256);
}
```

---

## 6. AzothHub — Singleton Router

### Purpose

Single entry point for all user operations across all pools.

### Storage

```solidity
struct AzothHubState {
    IAzothConfig config;

    struct Stake {
        uint256 depositedVolatile;
        uint256 almHeld;
        uint256 stableDebt;
        uint48  openedAt;
    }
    mapping(address => mapping(bytes32 => Stake)) public stakes;

    mapping(bytes32 => uint256) public poolTotalDepositsVolatile;
    mapping(bytes32 => uint256) public poolUserCount;

    uint256[30] __gap;
}
```

### Write Functions (shell)

```solidity
contract AzothHub is UUPSUpgradeable, ReentrancyGuardUpgradeable, PausableUpgradeable, AccessControlUpgradeable {
    using HubActions for AzothHubState;

    function open(bytes32 poolId, uint256 volatileAmount, uint256 minALM) external nonReentrant whenNotPaused;
    function close(bytes32 poolId, uint256 minVolatileOut) external nonReentrant;
    function reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut) external nonReentrant;
    function topUp(bytes32 poolId, uint256 amountA, uint256 amountB) external nonReentrant;
    function payDown(bytes32 poolId, uint256 stableAmount) external nonReentrant;
    function liquidate(bytes32 poolId, address user, uint256 repayAmount) external nonReentrant;
    function launchPool(...) external onlyRole(ADMIN_ROLE) returns (bytes32 poolId);
}
```

### HubActions Library — Full Orchestration

```solidity
library HubActions {

    function open(AzothHubState storage s, bytes32 poolId, uint256 volatileAmount, uint256 minALM) external {
        // 1. Pull volatile from user
        // 2. Compute borrowAmount = equal USD value in stable
        //    borrowStable = TokenMath.fromUSD(
        //        TokenMath.toUSD(volatileAmount, volatilePrice, decVolatile),
        //        stablePrice, decStable
        //    )
        // 3. CDP.openDebt(user, borrowStable) → USDC to Hub
        // 4. ALM.addLiquidity(volatile, stable, ..., Hub) → almMinted
        // 5. CDP.lockCollateral(user, almMinted)
        // 6. Record stake
        // 7. Emit PositionOpened
    }

    function close(AzothHubState storage s, bytes32 poolId, uint256 minVolatileOut) external {
        // 1. CDP.unlockCollateral(user, almHeld)
        // 2. ALM.removeLiquidity(almHeld, ..., Hub) → gotA, gotB
        // 3. Repay debt: use gotB, swap gotA if needed
        // 4. CDP.settleDebt(user, debt)
        // 5. Swap leftover stable → volatile (optional)
        // 6. Transfer net volatile to user
        // 7. Delete stake, emit PositionClosed
    }

    function topUp(AzothHubState storage s, bytes32 poolId, uint256 amountA, uint256 amountB) external {
        // 1. Pull tokens from user
        // 2. CDP.boostCollateral(user, amtA, amtB)
        //    → CDP deposits into ALM, gets ALM tokens, adds to user's collateral
        // 3. Update stake.almHeld, emit CollateralBoosted
    }

    function payDown(AzothHubState storage s, bytes32 poolId, uint256 stableAmount) external {
        // 1. Pull USDC from user
        // 2. CDP.settleDebt(user, amount)
        // 3. Update stake.stableDebt, emit DebtReduced
    }
}
```

### HubViewer — All User Position Reads

```solidity
contract HubViewer is IHubViewer {

    struct StakeView {
        bytes32 poolId;
        address volatile; address stable;
        string volatileSymbol; string stableSymbol;
        uint256 depositedVolatile;
        uint256 almHeld; uint256 stableDebt;
        uint48 openedAt;
        uint256 almValueUSD; uint256 debtValueUSD;
        uint256 equityUSD; uint256 equityInVolatile;
        uint256 collateralRatioBps; uint256 healthFactor;
        bool liquidatable; uint256 liquidationPrice;
        int256 pnlUSD; uint256 currentVolatilePrice;
    }

    function allStakes(address user) external view returns (StakeView[] memory);
    function stakeDetails(address user, bytes32 poolId) external view returns (StakeView memory);
    function hasPosition(address user, bytes32 poolId) external view returns (bool);

    struct OpenPreview {
        uint256 willBorrowStable;
        uint256 estimatedALM;
        uint256 initialCollateralRatioBps;
        uint256 liquidationPriceUSD;
    }
    function previewOpen(bytes32 poolId, uint256 volatileAmount) external view returns (OpenPreview memory);

    struct ClosePreview {
        uint256 almToBurn;
        uint256 estimatedVolatileBack;
        uint256 estimatedStableBack;
        uint256 debtToRepay;
        uint256 netVolatileAfterDebt;
        int256  pnlVsHolding;
    }
    function previewClose(address user, bytes32 poolId) external view returns (ClosePreview memory);

    function poolVolatileDeposited(bytes32 poolId) external view returns (uint256);
    function poolActiveUsers(bytes32 poolId) external view returns (uint256);
}
```

---

## 7. AzothLens — Frontend Data Layer

Aggregates all Viewers. Single data source for the frontend.

```solidity
contract AzothLens {

    // ─── Protocol Dashboard ──────────────────────────────────
    struct ProtocolSnapshot {
        uint256 totalValueLockedUSD;
        uint256 totalStableSupplied;
        uint256 totalStableBorrowed;
        uint256 totalStableAvailable;
        uint256 totalFeesEarnedUSD;
        uint256 activePools;
        uint256 activePositions;
    }
    function protocolSnapshot() external view returns (ProtocolSnapshot memory);

    // ─── Pool Cards (listing page) ──────────────────────────
    struct PoolCard {
        bytes32 poolId;
        address volatile; address stable;
        string volatileSymbol; string stableSymbol;
        uint8 decimalsVolatile; uint8 decimalsStable;
        uint24 feeTier;
        uint256 engineTVL_USD; uint256 almSupply; uint256 almPriceUSD;
        int24 currentTick;
        int24[2] wideRange; int24[2] baseRange; int24[2] limitRange;
        uint128 wideLiquidity; uint128 baseLiquidity; uint128 limitLiquidity;
        uint256 cdpTotalSupplied; uint256 cdpAvailable;
        uint256 cdpUtilBps; uint256 cdpSharePrice; uint256 cdpFeesEarned;
        uint256 totalDepositsVolatile; uint256 activeUsers;
        uint256 estimatedLpApyBps; uint256 estimatedSupplyApyBps;
        bool live;
    }
    function poolCard(bytes32 poolId) external view returns (PoolCard memory);
    function allPoolCards() external view returns (PoolCard[] memory);

    // ─── User Portfolio ──────────────────────────────────────
    struct PortfolioEntry {
        bytes32 poolId; string pairLabel;
        uint256 depositedVolatile; uint256 currentEquityUSD;
        uint256 currentEquityVolatile; int256 pnlUSD; int256 pnlPercent;
        uint256 collateralRatioBps; uint256 healthFactor;
        bool liquidatable; uint256 liquidationPriceUSD;
        uint256 almHeld; uint256 almValueUSD;
        uint256 stableDebt; uint256 debtValueUSD;
    }
    function userPortfolio(address user) external view returns (PortfolioEntry[] memory);
    function userPortfolioEntry(address user, bytes32 poolId) external view returns (PortfolioEntry memory);

    // ─── Supplier View ───────────────────────────────────────
    struct SupplierView {
        bytes32 poolId; string pairLabel;
        uint256 sharesHeld; uint256 shareValueUSD;
        uint256 redeemableUSDC; uint256 apyBps;
    }
    function supplierPositions(address user) external view returns (SupplierView[] memory);

    // ─── Estimators ──────────────────────────────────────────
    function estimateOpen(bytes32 poolId, uint256 volatileAmount)
        external view returns (uint256 borrow, uint256 estALM, uint256 crBps, uint256 liqPrice);
    function estimateClose(address user, bytes32 poolId)
        external view returns (uint256 estVolatile, uint256 debtRepay, int256 estPnl);
    function estimateTopUp(address user, bytes32 poolId, uint256 amtA, uint256 amtB)
        external view returns (uint256 estALM, uint256 newCR, uint256 newLiqPrice);
    function estimatePayDown(address user, bytes32 poolId, uint256 stable)
        external view returns (uint256 newDebt, uint256 newCR, uint256 newLiqPrice);

    // ─── Oracle Data ─────────────────────────────────────────
    function volatilePrice(bytes32 poolId) external view returns (uint256);
    function stablePrice(bytes32 poolId) external view returns (uint256);
    function spotTick(bytes32 poolId) external view returns (int24);
    function twapTick(bytes32 poolId) external view returns (int24);

    // ─── Liquidation Scanner ─────────────────────────────────
    struct LiquidatablePosition {
        address user; bytes32 poolId;
        uint256 debt; uint256 collateralValueUSD;
        uint256 healthFactor; uint256 maxRepay; uint256 estimatedBonus;
    }
    function scanLiquidatable(address[] calldata users) external view returns (LiquidatablePosition[] memory);
}
```

---

## 8. Pricing Formulas

### 8A. ALM Token Price

```
netA = Σ positionTokensA_r  +  Σ pendingFeesA_r × lpShare  +  idleA
netB = Σ positionTokensB_r  +  Σ pendingFeesB_r × lpShare  +  idleB

where lpShare = (10000 - cdpFeeShareBps - protocolFeeShareBps) / 10000
      idleA   = tokenA.balanceOf(alm) - treasuryOwedA - cdpOwedA
      idleB   = tokenB.balanceOf(alm) - treasuryOwedB - cdpOwedB

almPrice = (netA × priceA + netB × priceB) / almTotalSupply    [WAD]
```

### 8B. CDP Share Price

```
cdpAssets = poolAvailable + poolBorrowed + earnedFeesStable + pendingCdpFeesInStable

cdpSharePrice = cdpAssets / cdpTotalSupply    [stableDecimals]
```

### 8C. User Equity

```
collateralUSD = almHeld × almPrice
debtUSD       = stableDebt × stablePrice
equityUSD     = collateralUSD - debtUSD
crBps         = collateralUSD × 10000 / debtUSD        (200% at entry)
healthFactor  = collateralUSD / (debtUSD × liqThreshold/10000)
liquidatable  = healthFactor < 1e18
```

### 8D. System Invariant

```
ALM gross value = Σ(user equity) + Σ(debt) + Σ(cdp fees) + Σ(treasury fees)
```

---

## 9. Tick Arithmetic & Range Geometry

### Percentage → Ticks (for tickSpacing = 10)

```
±70%  →  ln(1.70)/ln(1.0001) ≈ 5306  →  5310 ticks
±30%  →  ln(1.30)/ln(1.0001) ≈ 2624  →  2630 ticks
± 5%  →  ln(1.05)/ln(1.0001) ≈  488  →   490 ticks
```

### Range Building from Current Tick

```
floor = alignDown(tick, 10),  ceil = floor + 10

Wide:   [clamp(floor - 5310), clamp(ceil + 5310)]
Base:   [floor - 2630, ceil + 2630]
Limit:  bid = [floor - 490, floor]  OR  ask = [ceil, ceil + 490]
```

### Unclaimed Fee Calculation

Uses `feeGrowthGlobalX128`, `feeGrowthOutsideX128` at lower/upper ticks, and
`feeGrowthInsideLastX128` from the position to compute pending fees.
See `EngineRanges.pendingFees()`.

---

## 10. Decimal Normalization

```solidity
library TokenMath {
    uint256 constant WAD = 1e18;
    uint256 constant CHAINLINK_BASE = 1e8;

    function normalize(uint256 amount, uint8 dec) internal pure returns (uint256);   // → WAD
    function denormalize(uint256 wad, uint8 dec) internal pure returns (uint256);    // WAD → native
    function toUSD(uint256 amount, uint256 priceUSD, uint8 dec) internal pure returns (uint256);  // → WAD USD
    function fromUSD(uint256 valueWAD, uint256 priceUSD, uint8 dec) internal pure returns (uint256); // → native
}

// Example: 1 WETH → 3000 USDC borrow
// toUSD(1e18, 3000e8, 18) = 3000e18 ✓
// fromUSD(3000e18, 1e8, 6) = 3000e6 ✓
```

Decimals are fetched once during pool registration via `IERC20Metadata.decimals()` and
cached in `AzothConfig.PoolEntry`. No contract ever needs decimals passed as a parameter.

---

## 11. User Flows

### Open (Deposit)

```
User calls: hub.open(poolId, 1e18 WETH, minALM)

 1. Hub pulls 1e18 WETH from user
 2. Hub computes borrowStable = $3000 → 3000e6 USDC
 3. Hub → CDP.openDebt(user, 3000e6) → USDC to Hub
 4. Hub → ALM.addLiquidity(1e18, 3000e6, ..., Hub) → almMinted
 5. ALM → pool.mint(wide/base/limit)
 6. Hub → CDP.lockCollateral(user, almMinted)
 7. Hub records stake, emits PositionOpened
```

### Close (Withdraw)

```
User calls: hub.close(poolId, minVolatileOut)

 1. Hub → CDP.unlockCollateral(user, almHeld)
 2. Hub → ALM.removeLiquidity(almHeld, ..., Hub) → gotA, gotB
 3. Repay debt using gotB, swap gotA if short
 4. Hub → CDP.settleDebt(user, debt)
 5. Transfer net volatile to user
 6. Delete stake, emit PositionClosed
```

### Top-Up (Add Collateral)

```
User calls: hub.topUp(poolId, amtA, amtB)

 1. Hub pulls tokenA + tokenB from user
 2. Hub → CDP.boostCollateral(user, amtA, amtB)
    → CDP deposits into ALM → gets ALM tokens → adds to user's collateral
 3. Update stake, emit CollateralBoosted
```

### Pay Down (Repay Debt)

```
User calls: hub.payDown(poolId, stableAmount)

 1. Hub pulls USDC from user
 2. Hub → CDP.settleDebt(user, amount)
 3. Update stake, emit DebtReduced
```

---

## 12. Rebalance Engine

### Passive

```
Keeper → engine.executeRebalance()
  Preconditions: cooldown elapsed, tick moved, TWAP safe
  Steps: drain 3 ranges → split fees → compute new ranges → redeploy
```

### Active

```
Keeper → engine.executeSwapRebalance(instruction)
  Steps: drain → deploy wide+base → external swap → verify → drain → redeploy all
```

---

## 13. Liquidation System

### Trigger: `healthFactor < 1.0` (i.e., collateral ratio < liquidation threshold)

```
Anyone → hub.liquidate(poolId, user, repayAmount)
  → cdp.seize(user, repayAmount)

  1. Verify healthFactor < 1.0
  2. Cap repay at maxLiquidationCloseBps % of debt
  3. Compute ALM seized = repayValue × (1 + bonusBps/10000) / almPrice
  4. Pull USDC from liquidator
  5. Reduce user's debt and collateral
  6. Transfer ALM to liquidator
  7. Bad debt: if collateral exhausted and debt remains → socialize
```

---

## 14. Events Catalogue

### AzothConfig

```solidity
event PoolRegistered(bytes32 indexed poolId, address uniPool, address engine, address lending, address volatile, address stable);
event PoolStatusChanged(bytes32 indexed poolId, bool live);
event ParamUpdated(string indexed name, uint256 prev, uint256 next);
event KeeperSet(address indexed keeper, bool active);
event SwapRouterSet(address indexed router, bool active);
```

### AzothALM (Engine)

```solidity
event LiquidityAdded(address indexed sender, address indexed recipient, uint256 minted, uint256 usedA, uint256 usedB);
event LiquidityRemoved(address indexed sender, address indexed recipient, uint256 burned, uint256 gotA, uint256 gotB);
event RangesUpdated(int24 tick, int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU);
event FeeSplit(int24 tL, int24 tU, uint128 vaultA, uint128 vaultB, uint128 cdpA, uint128 cdpB, uint128 treasA, uint128 treasB);
event RebalanceExecuted(int24 newAnchor, uint256 balA, uint256 balB, uint256 supply, bool swapped);
event CdpFeesDrained(uint256 feeA, uint256 feeB);
event TreasuryFeesDrained(address indexed dest, uint256 feeA, uint256 feeB);
event EmergencyExit(uint256 recoveredA, uint256 recoveredB);
event BalanceSnapshot(int24 tick, uint256 idleA, uint256 idleB, uint256 supply);
```

### AzothCDP (Lending)

```solidity
event StableSupplied(address indexed supplier, uint256 amount, uint256 shares);
event StableRedeemed(address indexed supplier, uint256 amount, uint256 shares);
event DebtOpened(address indexed borrower, uint256 stableAmount);
event DebtSettled(address indexed borrower, uint256 stableAmount, uint256 remaining);
event CollateralLocked(address indexed borrower, uint256 almAmount, uint256 total);
event CollateralUnlocked(address indexed borrower, uint256 almAmount, uint256 remaining);
event CollateralBoosted(address indexed borrower, uint256 amtA, uint256 amtB, uint256 almMinted);
event PositionSeized(address indexed borrower, address indexed liquidator, uint256 repaid, uint256 almTaken, uint256 debtLeft, uint256 collateralLeft);
event BadDebt(address indexed borrower, uint256 amount);
event FeesHarvested(uint256 feeA, uint256 feeB, uint256 stableEquivalent);
```

### AzothHub

```solidity
event PositionOpened(address indexed user, bytes32 indexed poolId, uint256 volatileIn, uint256 stableBorrowed, uint256 almMinted);
event PositionClosed(address indexed user, bytes32 indexed poolId, uint256 volatileOut, uint256 stableReturned, uint256 debtRepaid);
event PositionReduced(address indexed user, bytes32 indexed poolId, uint256 almRemoved, uint256 volatileOut, uint256 debtRepaid, uint256 almRemaining, uint256 debtRemaining);
event CollateralBoosted(address indexed user, bytes32 indexed poolId, uint256 amtA, uint256 amtB, uint256 almMinted);
event DebtReduced(address indexed user, bytes32 indexed poolId, uint256 stableRepaid, uint256 debtRemaining);
event LiquidationTriggered(address indexed user, bytes32 indexed poolId, address indexed liquidator, uint256 repaid, uint256 almSeized);
event PoolLaunched(bytes32 indexed poolId, address uniPool, address engine, address lending);
```

---

## 15. Upgradeability & Storage Discipline

- **UUPS** (EIP-1822) via OpenZeppelin `UUPSUpgradeable`
- **EIP-7201** namespaced storage per contract
- `__gap[N]` arrays on every upgradeable contract
- Viewer contracts are NOT proxied (immutable, cheaply redeployed)
- Upgrade gated by `UPGRADER_ROLE` behind 48h timelock

### Deployment Order

```
1. Libraries (EngineCore, EngineRebalancer, EngineRanges, LendingCore, LendingAccounting, HubActions)
2. Implementations (AzothConfig, AzothALM, AzothCDP, AzothHub)
3. Proxies with initialize()
4. Per-pool: ALM proxy, CDP proxy, EngineViewer, LendingViewer
5. Register in Config
6. HubViewer, AzothLens (no proxy)
```

---

## 16. Access Control Matrix

| Role | Held By | Permissions |
|---|---|---|
| `DEFAULT_ADMIN` | Timelock (48h) | Grant/revoke roles |
| `ADMIN_ROLE` | Timelock (24h) | Config setters, pool registration, upgrade |
| `UPGRADER_ROLE` | Timelock (48h) | UUPS upgradeTo |
| `GUARDIAN_ROLE` | 2-of-5 multisig | pause, emergencyExitPool |
| `KEEPER_ROLE` | Keeper bots | rebalance, harvestFees |
| `HUB_ROLE` | AzothHub proxy | openDebt, settleDebt, lockCollateral, etc. |

---

## 17. External Addresses & Fork Config

```
RPC:         https://arb-mainnet.g.alchemy.com/v2/y1Fa1Y7JvsDOE5ILzUYdO
Fork Block:  448166560

WETH/USDC 0.05% Pool:  0xC6962004f452bE9203591991D15f6b388e09E8D0
SwapRouter02:           0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45
WETH (token0):          0x82aF49447D8a07e3bd95BD0d56f35241523fBab1  (18 dec)
USDC (token1):          0xaf88d065e77c8cC2239327C5EDb3A432268e5831  ( 6 dec)
ETH/USD Chainlink SVR:  0xe4dF63Bf89fD868A899F2422B030709FD79Be921  ( 8 dec)
USDC/USD Chainlink SVR: 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd  ( 8 dec)

Range config: Wide ±5310, Base ±2630, Limit ±490 (ticks, tickSpacing=10)
Wide weight: 3000 bps (30% of liquidity)
```

---

## 18. Library Architecture & Bytecode Strategy

All business logic in libraries with `external` functions → `DELEGATECALL` from thin shells.

```
AzothALM shell (~4KB) → EngineCore (~12KB), EngineRebalancer (~8KB), EngineRanges (~5KB)
AzothCDP shell (~3KB) → LendingCore (~8KB), LendingAccounting (~4KB)
AzothHub shell (~3KB) → HubActions (~10KB)
```

Dependencies: OpenZeppelin v5.1.0, Solmate v6, Uniswap v3-core/periphery.

---

## 19. Exhaustive Test Specification

All tests run on an Arbitrum mainnet fork at block `448166560`. Real Uniswap V3 swaps
are used to generate trading fees, move prices, and create impermanent loss.
No mocks for the pool — all pool state is real.

### 19.0 Test Infrastructure

**Base contract** (`AzothTestBase`) provides:

- Fork setup with labeled addresses for trace readability
- 10 named test actors: deployer, admin, guardian, keeper, alice (LP), bob (LP), carol (USDC supplier), dave (USDC supplier), eve (liquidator), attacker
- Each actor pre-funded with WETH + USDC via `deal()`
- Swap helpers that execute real trades on the forked WETH/USDC 0.05% pool via SwapRouter02
- `_generateFees(usdcVolume)` — round-trip swaps that create fees without permanently moving price
- `_crashPrice(wethAmount)` — massive WETH sell to push price DOWN (causes IL)
- `_pumpPrice(usdcAmount)` — massive USDC buy to push price UP
- `_snapshotProtocol()` — captures every protocol state variable into a struct for before/after diff
- `_snapshotUser(address)` — captures a user's wallet balances, ALM balance, CDP shares, hub stake, and CDP debt entry
- High-level helpers: `_openPosition`, `_closePosition`, `_supplyUsdc`, `_topUpCollateral`, `_payDownDebt`, `_rebalance`, `_harvestFees`, `_liquidatePosition`
- `_assertApproxBps(actual, expected, toleranceBps)` for percentage-tolerance assertions

---

### 19.1 AzothConfig Tests

**File:** `test/unit/AzothConfig.t.sol`

#### Initialization
- `test_config_initialize_setsAdmin` — deployer has DEFAULT_ADMIN_ROLE and ADMIN_ROLE, all default param values are correct
- `test_config_initialize_cannotReinitialize` — second initialize() call reverts
- `test_config_initialize_zeroAdminReverts` — address(0) admin rejected

#### Global Parameter Setters (6-test pattern per setter × 15 setters = ~90 tests)

For EACH of these setters — `setCdpFeeShareBps`, `setProtocolFeeShareBps`, `setLiquidationThresholdBps`, `setLiquidationBonusBps`, `setMaxLiquidationCloseBps`, `setRebalanceCooldownSeconds`, `setTwapWindowSeconds`, `setMaxTwapDeviationTicks`, `setMinTickMovement`, `setMaxSwapSlippageBps`, `setMaxUtilizationBps`, `setTreasury`, `setHub`, `setKeeper`, `setSwapRouter`:

- `test_config_set<Param>_updatesValue` — read before, write, read after, assert changed
- `test_config_set<Param>_emitsEvent` — expect `ParamUpdated(name, oldVal, newVal)`
- `test_config_set<Param>_onlyAdmin` — call from non-admin reverts with AccessControl error
- `test_config_set<Param>_boundaryMax` — max valid value accepted or reverts if above cap
- `test_config_set<Param>_boundaryZero` — zero value accepted or rejected per business logic
- `test_config_set<Param>_overflowProtection` — values above type max or above logical cap revert

#### Pool Registration
- `test_config_registerPool_storesAllFields` — verify every field in PoolEntry: engine, lending, engineViewer, lendingViewer, uniPool, volatile, stable, feeds, decimals (auto-fetched as 18 and 6), tickSpacing (10), thresholds, weight, live=true
- `test_config_registerPool_fetchesDecimalsAutomatically` — decimalsVolatile == IERC20Metadata(WETH).decimals(), no manual input needed
- `test_config_registerPool_addsToPoolList` — poolList.length increases by 1, last entry is new poolId
- `test_config_registerPool_setsReverseMappings` — engineToPool[engine] == poolId, lendingToPool[lending] == poolId
- `test_config_registerPool_computesPoolIdCorrectly` — poolId == keccak256(abi.encodePacked(uniPool))
- `test_config_registerPool_emitsEvent` — PoolRegistered with all indexed params
- `test_config_registerPool_onlyAdmin` — non-admin reverts
- `test_config_registerPool_duplicatePoolReverts` — same uniPool address twice reverts
- `test_config_registerPool_wideNotAlignedToTickSpacingReverts` — 5311 not divisible by 10 → revert
- `test_config_registerPool_baseNotAlignedReverts` — 2631 → revert
- `test_config_registerPool_limitNotAlignedReverts` — 491 → revert
- `test_config_registerPool_wideNotGreaterThanBaseReverts` — wide=2000 base=3000 → revert
- `test_config_registerPool_baseNotGreaterThanLimitReverts` — base=400 limit=500 → revert
- `test_config_registerPool_wideWeightExceeds100Reverts` — 10001 → revert

#### Pool Management
- `test_config_setPoolLive_togglesFlag` — false then true, verify isPoolLive each time
- `test_config_setPoolLive_emitsEvent` — PoolStatusChanged
- `test_config_setPoolLive_onlyAdmin`
- `test_config_setPoolLive_nonexistentPoolReverts`
- `test_config_setPoolRanges_updatesAllThree` — verify all 3 thresholds changed
- `test_config_setPoolRanges_validatesAlignment` — misaligned reverts
- `test_config_setPoolRanges_validatesOrdering` — wide < base reverts

#### Read Functions
- `test_config_getPool_returnsCorrectStruct` — all fields match registration
- `test_config_getPoolCount_afterRegistration` — returns correct count
- `test_config_getPoolIdAt_validIndex` — returns correct poolId
- `test_config_getPoolIdAt_outOfBoundsReverts`
- `test_config_getAllPoolIds_returnsFullArray` — register 3 → array length 3

---

### 19.2 EngineRanges Library Tests

**File:** `test/unit/EngineRanges.t.sol`

#### Tick Alignment
- `test_alignDown_positiveTick` — alignDown(196215, 10) == 196210
- `test_alignDown_negativeTick` — alignDown(-196215, 10) == -196220 (rounds toward -∞)
- `test_alignDown_exactMultiple` — alignDown(196210, 10) == 196210 (no change)
- `test_alignDown_zeroTick` — alignDown(0, 10) == 0
- `test_alignDown_negativeExactMultiple` — alignDown(-196210, 10) == -196210

#### Tick Clamping
- `test_clamp_withinBounds` — unchanged
- `test_clamp_exceedsPositiveMax` — clamped to MAX_TICK
- `test_clamp_exceedsNegativeMax` — clamped to -MAX_TICK
- `test_clamp_exactlyAtBoundary` — unchanged at boundary

#### Range Building
- `test_buildRanges_correctWideBoundaries` — at tick -196215: verify wL = floor - 5310, wU = ceil + 5310
- `test_buildRanges_correctBaseBoundaries` — verify bL, bU with baseRangeTicks=2630
- `test_buildRanges_correctLimitBid` — bid: [floor - 490, floor]
- `test_buildRanges_correctLimitAsk` — ask: [ceil, ceil + 490]
- `test_buildRanges_wideClampedAtMaxTick` — near MAX_TICK boundary
- `test_buildRanges_wideClampedAtMinTick` — near MIN_TICK boundary
- `test_buildRanges_atZeroTick` — ranges symmetric around 0

#### Position Token Amounts (using real pool state)
- `test_positionTokens_priceInRange` — both amountA > 0 and amountB > 0
- `test_positionTokens_priceBelowRange` — amountA > 0, amountB == 0
- `test_positionTokens_priceAboveRange` — amountA == 0, amountB > 0
- `test_positionTokens_roundUpVsDown` — roundUp=true ≥ roundUp=false, diff ≤ 1 wei
- `test_positionTokens_zeroLiquidity` — both 0
- `test_positionTokens_fullRange` — MIN_TICK to MAX_TICK, both tokens present

#### Liquidity From Tokens
- `test_maxLiquidity_balanced` — equal value both tokens → nonzero liquidity
- `test_maxLiquidity_onlyTokenA` — availB=0 → returns liquidity only if price above range
- `test_maxLiquidity_onlyTokenB` — availA=0 → returns liquidity only if price below range
- `test_maxLiquidity_zeroTokens` — returns 0

#### Pending Fee Calculation (real pool with real trades)
- `test_pendingFees_noTrading` — fees == 0 after mint with no swaps
- `test_pendingFees_afterSwaps` — execute $500k of real swaps through pool, verify fees > 0
- `test_pendingFees_outOfRangePosition` — position entirely out of range during swaps → fees == 0
- `test_pendingFees_matchesCollectedFees` — compute pending, then burn(0)+collect, verify amounts match within 1 wei

---

### 19.3 TokenMath Library Tests

**File:** `test/unit/TokenMath.t.sol`

#### Normalize (any decimals → WAD 18)
- `test_normalize_18dec` — 1e18 → 1e18 (identity)
- `test_normalize_6dec` — 1e6 → 1e18
- `test_normalize_8dec` — 1e8 → 1e18
- `test_normalize_0dec` — 1 → 1e18
- `test_normalize_zeroAmount` — 0 → 0 for any decimals
- `test_normalize_dustAmount_6dec` — 1 USDC-wei → 1e12

#### Denormalize (WAD → native decimals)
- `test_denormalize_18dec` — identity
- `test_denormalize_6dec` — 1e18 → 1e6
- `test_denormalize_roundsDown` — sub-unit WAD → 0

#### Round-Trip
- `test_roundTrip_18dec` — denormalize(normalize(x, 18), 18) == x
- `test_roundTrip_6dec` — exact for whole units, 1-wei loss possible for sub-units

#### toUSD (token amount → USD WAD)
- `test_toUSD_1weth_at_3000` — toUSD(1e18, 3000e8, 18) == 3000e18
- `test_toUSD_1usdc_at_1dollar` — toUSD(1e6, 1e8, 6) == 1e18
- `test_toUSD_3000usdc` — toUSD(3000e6, 1e8, 6) == 3000e18
- `test_toUSD_halfWeth` — toUSD(0.5e18, 3000e8, 18) == 1500e18
- `test_toUSD_zeroAmount` — 0
- `test_toUSD_zeroPrice` — 0
- `test_toUSD_8dec_token` — 1e8 WBTC at $50,000 = 50000e18
- `test_toUSD_usdc_depeg` — 1000 USDC at $0.99 = 990e18

#### fromUSD (USD WAD → native token amount)
- `test_fromUSD_3000_to_weth` — fromUSD(3000e18, 3000e8, 18) == 1e18
- `test_fromUSD_3000_to_usdc` — fromUSD(3000e18, 1e8, 6) == 3000e6
- `test_fromUSD_dustValue` — $0.000001 → 1 USDC-wei
- `test_fromUSD_subDust` — below 1 USDC-wei → 0

#### Cross-Token Conversion
- `test_crossConversion_1weth_to_usdc` — toUSD(1 WETH, $3000) → fromUSD to USDC = 3000e6
- `test_crossConversion_5000usdc_to_weth` — = 1.666 WETH

#### Fuzz
- `testFuzz_roundTrip(amount, decimals)` — denormalize(normalize(x)) ≤ x, diff ≤ 1
- `testFuzz_toUSD_positive(amount, price)` — positive inputs → positive output
- `testFuzz_fromUSD_toUSD_bounded(amount, price, dec)` — fromUSD(toUSD(x)) ≤ x, diff ≤ 1 native unit

---

### 19.4 PriceFetcher Library Tests

**File:** `test/unit/PriceFetcher.t.sol`

- `test_readUSD_returnsCorrectPrice` — ETH/USD feed returns ~$3000 at fork block, in WAD
- `test_readUSD_normalizesTo18Decimals` — Chainlink 8-dec → WAD 18-dec
- `test_readUSD_negativePriceReverts` — mock feed returning negative → revert
- `test_readUSD_stalePriceReverts` — mock feed with old updatedAt → revert
- `test_readUSD_zeroPriceReverts` — mock feed returning 0 → revert
- `test_twapTick_matchesManualCalculation` — compare with manual pool.observe()
- `test_twapTick_differentWindows` — 30min vs 60min vs 5min produce different values

---

### 19.5 EngineCore Library Tests

**File:** `test/unit/EngineCore.t.sol`

#### First Deposit
- `test_addLiquidity_first_mintsCorrectShares` — minted = max(usedA, usedB) - SEED_LOCK
- `test_addLiquidity_first_locksSeedToDeadAddress` — balanceOf(0xdead) == 1000
- `test_addLiquidity_first_pullsExactTokens` — sender balance decreases by usedA/usedB, ALM balance increases
- `test_addLiquidity_first_deploysLiquidityToAllRanges` — pool.positions for wide/base/limit all have liquidity > 0
- `test_addLiquidity_first_zeroAmountsReverts`
- `test_addLiquidity_first_returnsCorrectUsedAmounts` — usedA ≤ maxA, usedB ≤ maxB

#### Subsequent Deposits
- `test_addLiquidity_subsequent_proportionalToHoldings` — 2nd deposit of half the value → ~50% of existing supply minted
- `test_addLiquidity_subsequent_excessTokenReturned` — if ratio mismatch, unused token stays with sender
- `test_addLiquidity_subsequent_minAmountAReverts` — usedA < minA → revert
- `test_addLiquidity_subsequent_minAmountBReverts` — usedB < minB → revert
- `test_addLiquidity_subsequent_pokesPositionsFirst` — after swaps generate fees, deposit pokes fee accumulators before share calc
- `test_addLiquidity_subsequent_supplyCapEnforced` — exceeding cap reverts
- `test_addLiquidity_subsequent_zeroSharesReverts` — dust deposit computing 0 shares → revert
- `test_addLiquidity_subsequent_doesNotChangeOtherUsersBalance` — alice deposits, bob's ALM unchanged
- `test_addLiquidity_subsequent_almSupplyIncreasesExactly` — supply_after == supply_before + minted

#### removeLiquidity
- `test_removeLiquidity_returnsProportionalTokens` — 50% of supply → ~50% of each token
- `test_removeLiquidity_burnsShares` — totalSupply decreases by burnAmount
- `test_removeLiquidity_includesProportionalIdleBalance` — idle tokens in ALM included
- `test_removeLiquidity_includesProportionalFees` — net of protocol + CDP cuts
- `test_removeLiquidity_splitsFeesCorrectly` — treasuryOwed and cdpOwed increase by correct bps cuts, user gets remainder
- `test_removeLiquidity_minAReverts` — gotA < minA → revert
- `test_removeLiquidity_minBReverts` — gotB < minB → revert
- `test_removeLiquidity_zeroSharesReverts`
- `test_removeLiquidity_moreThanBalanceReverts`
- `test_removeLiquidity_toZeroAddressReverts`
- `test_removeLiquidity_fullWithdrawal` — burns 100% of user's shares, positions reduced but other depositors' liquidity remains
- `test_removeLiquidity_lastWithdrawal` — only depositor exits, totalSupply == SEED_LOCK
- `test_removeLiquidity_burnFromAllThreeRanges` — pool liquidity decreases in wide, base, AND limit

---

### 19.6 EngineRebalancer Library Tests

**File:** `test/unit/EngineRebalancer.t.sol`

#### Preconditions
- `test_rebalance_cooldownNotElapsed_reverts` — rebalance immediately after previous → revert
- `test_rebalance_cooldownElapsed_succeeds` — advance time past cooldown + move tick → succeeds
- `test_rebalance_tickNotMoved_reverts` — advance time but don't move price enough → revert
- `test_rebalance_tickMovedEnough_succeeds` — trade enough to move tick past minTickMovement → succeeds
- `test_rebalance_twapDeviationTooLarge_reverts` — massive swap to push spot far from TWAP → revert
- `test_rebalance_twapWithinBounds_succeeds` — spot close to TWAP → succeeds
- `test_rebalance_firstRebalance_noCooldownRequired` — lastRebalanceAt == 0 → no cooldown check

#### Passive Rebalance Execution
- `test_passive_drainsAllThreeRanges` — old positions have 0 liquidity after rebalance
- `test_passive_collectsAllTokensAndFees` — ALM contract holds all tokens, nothing left in pool positions
- `test_passive_splitsFeesCorrectly` — treasuryOwed and cdpOwed increase by correct protocol/cdp bps of gross fees
- `test_passive_computesNewRangesFromCurrentTick` — new wL/wU/bL/bU/lL/lU centered on new tick, not old
- `test_passive_deploysWideWithCorrectWeight` — wide range gets ~30% of max liquidity
- `test_passive_deploysBaseWithMaxRemaining` — base gets max balanced liquidity from what's left
- `test_passive_deploysLimitBasedOnExcess` — if excess tokenA: limit is ask order above tick; if excess tokenB: bid below tick
- `test_passive_updatesAnchorTick` — anchorTick == currentTick after rebalance
- `test_passive_updatesTimestamp` — lastRebalanceAt == block.timestamp
- `test_passive_noValueLost` — total value before ≈ after within 0.5% (fee split moves value between buckets but total conserved)
- `test_passive_emitsAllEvents` — BalanceSnapshot, FeeSplit (per range), RangesUpdated, RebalanceExecuted

#### Active Rebalance
- `test_active_swapsViaWhitelistedRouter` — swap executes, balances change
- `test_active_nonWhitelistedRouterReverts` — unwhitelisted router → revert
- `test_active_slippageExceedsMaxReverts` — bad swap losing more than maxSwapSlippageBps → revert
- `test_active_ratioDeviationExceedsMaxReverts` — post-swap token ratio still imbalanced → revert
- `test_active_approvesAndZerosAllowance` — router approval set then zeroed
- `test_active_redeploysAfterSwap` — all 3 ranges freshly deployed with balanced tokens
- `test_active_finalTwapCheckPasses` — TWAP verified both before and after swap
- `test_active_minReceivedEnforced` — instruction.minReceived not met → revert

---

### 19.7 EngineViewer Tests

**File:** `test/unit/EngineViewer.t.sol`

- `test_totalHoldings_matchesManualCalculation` — sum positionTokens for 3 ranges + idle
- `test_totalHoldings_roundUpVsDown` — roundUp=true ≥ roundUp=false per token
- `test_idleBalanceA_excludesOwedFees` — tokenA.balanceOf(alm) - treasuryOwedA - cdpOwedA
- `test_idleBalanceB_excludesOwedFees`
- `test_activeRanges_matchesStoredBoundaries`
- `test_rangeLiquidities_matchesPoolPositions` — each range liquidity matches pool.positions(key)
- `test_currentTick_matchesPoolSlot0`
- `test_tokenPriceUSD_calculatesCorrectly` — (netA × priceA + netB × priceB) / supply
- `test_tokenPriceUSD_atInitialDeposit` — reflects deposit value / supply
- `test_tokenPriceUSD_afterFeesAccrue` — price increases after real swaps generate fees
- `test_tokenPriceUSD_afterPriceDropWithIL` — price decreases when WETH drops
- `test_grossPendingFees_sumsAllRanges` — wide + base + limit fees
- `test_cdpPendingFees_isCorrectPortion` — gross × cdpFeeBps / 10000
- `test_vaultPendingFees_isRemainder` — gross - cdp - treasury
- `test_cooldownRemaining_decreasesOverTime` — check at t=0, t=half, t=full
- `test_isRebalanceReady_falseBeforeCooldown`
- `test_isRebalanceReady_trueWhenAllConditionsMet`
- `test_twapTick_matchesPoolObserve`
- `test_previewDeposit_matchesActualDeposit` — preview amounts ≈ real deposit amounts
- `test_previewWithdraw_matchesActualWithdraw`
- `test_depositRatio_reflectsCurrentHoldings` — bPerA ≈ totalB / totalA

---

### 19.8 LendingCore Library Tests

**File:** `test/unit/LendingCore.t.sol`

#### openDebt
- `test_openDebt_recordsDebtCorrectly` — debts[user].owedStable == stableAmount
- `test_openDebt_updatesPoolBorrowed` — poolBorrowed += stableAmount
- `test_openDebt_updatesPoolAvailable` — poolAvailable -= stableAmount
- `test_openDebt_updatesTotalOwedStable` — totalOwedStable += stableAmount
- `test_openDebt_transfersUSDCtoHub` — Hub USDC balance increases, CDP decreases
- `test_openDebt_emitsDebtOpened`
- `test_openDebt_onlyHub` — non-Hub caller reverts
- `test_openDebt_zeroAmountReverts`
- `test_openDebt_existingDebtReverts` — user already has position
- `test_openDebt_insufficientLiquidityReverts` — stableAmount > poolAvailable
- `test_openDebt_utilizationCapReverts` — would push util above maxUtilizationBps
- `test_openDebt_exactUtilizationCapSucceeds`

#### lockCollateral
- `test_lockCollateral_transfersALMfromHub` — ALM moves Hub → CDP
- `test_lockCollateral_updatesUserCollateral` — debts[user].collateralALM == almAmount
- `test_lockCollateral_updatesTotalCollateral` — totalCollateralALM += almAmount
- `test_lockCollateral_emitsCollateralLocked`
- `test_lockCollateral_onlyHub`

#### settleDebt
- `test_settleDebt_reducesDebt` — debts[user].owedStable decreases
- `test_settleDebt_updatesPoolBorrowed` — decreases
- `test_settleDebt_updatesPoolAvailable` — increases
- `test_settleDebt_capsAtExistingDebt` — repay 5000 on 3000 debt → only repays 3000
- `test_settleDebt_pullsUSDCfromHub`
- `test_settleDebt_emitsDebtSettled`
- `test_settleDebt_fullRepayZerosDebt`

#### unlockCollateral
- `test_unlockCollateral_transfersALMtoHub`
- `test_unlockCollateral_reducesUserCollateral`
- `test_unlockCollateral_healthCheckIfDebtExists` — remaining CR must stay above liquidation threshold
- `test_unlockCollateral_allowsFullRemovalIfNoDebt`
- `test_unlockCollateral_exceedsCollateralReverts`
- `test_unlockCollateral_wouldBreakHealthReverts` — removing too much → revert

#### boostCollateral
- `test_boostCollateral_depositsIntoALM` — ALM supply increases by almMinted
- `test_boostCollateral_addsToUserCollateral`
- `test_boostCollateral_improvesHealthFactor`
- `test_boostCollateral_emitsCollateralBoosted`

#### seize (liquidation)
- `test_seize_healthyPositionReverts` — hf ≥ 1.0 → revert
- `test_seize_unhealthySucceeds` — hf < 1.0 → executes
- `test_seize_capsRepayAtMaxPortion` — repay capped at maxLiquidationCloseBps % of debt
- `test_seize_calculatesSeizeWithBonus` — almTaken = repayValue × (1 + bonus) / almPrice
- `test_seize_capsSeizeAtTotalCollateral` — if calculated > user's collateral → capped
- `test_seize_pullsUSDCfromLiquidator`
- `test_seize_transfersALMtoLiquidator`
- `test_seize_reducesUserDebt`
- `test_seize_reducesUserCollateral`
- `test_seize_updatesAllPoolAggregates` — poolBorrowed, poolAvailable, totalOwed, totalCollateral
- `test_seize_emitsPositionSeized`
- `test_seize_returnsRemainingCollateralIfDebtCleared`
- `test_seize_badDebt_collateralExhaustedDebtRemains` — remaining debt is socialized, poolDeposits reduced, BadDebt event emitted

---

### 19.9 LendingViewer & LendingAccounting Tests

**File:** `test/unit/LendingViewer.t.sol`

- `test_sharePrice_initiallyOneToOne` — first USDC supplier: 1 USDC = 1 share
- `test_sharePrice_increasesWithFees` — after harvest, sharePrice > initial
- `test_sharePrice_decreasesWithBadDebt` — after bad debt, sharePrice < before
- `test_totalAssets_noFees` — equals poolDeposits
- `test_totalAssets_withEarnedFees` — poolDeposits + earnedFeesStable
- `test_totalAssets_withPendingFees` — includes estimated unharvested 10% from ALM
- `test_availableToBorrow_matchesPoolAvailable`
- `test_utilizationBps_calculation` — (poolBorrowed × 10000) / poolDeposits
- `test_debtPosition_allFieldsCorrect` — collateralALM, collateralValueUSD, owedStable, owedValueUSD, crBps, healthFactor, liquidatable
- `test_debtPosition_healthFactorFormula` — hf = collateralUSD / (debtUSD × liqThreshold/10000)
- `test_debtPosition_liquidatable_true` — when hf < 1e18
- `test_debtPosition_liquidatable_false` — when hf ≥ 1e18
- `test_liquidationTriggerPrice_belowCurrentForHealthy` — liqPrice < currentPrice
- `test_maxRepayable_matchesFormula` — debt × maxLiqCloseBps / 10000
- `test_maxRepayable_zeroForHealthy`
- `test_borrowerEquityUSD_equalsCollateralMinusDebt`
- `test_borrowerEquityInVolatile_correctConversion`

---

### 19.10 HubActions Library Tests

**File:** `test/unit/HubActions.t.sol`

#### open
- `test_open_pullsVolatileFromUser` — alice WETH decreases by volatileAmount
- `test_open_computesBorrowCorrectly` — borrowStable = fromUSD(toUSD(amount, volPrice, decVol), stabPrice, decStab). For 1 WETH at $3000 → 3000e6 USDC
- `test_open_borrowsFromCDP` — poolBorrowed increases, debts[user].owedStable == borrowStable
- `test_open_depositsIntoALM` — ALM totalSupply increases by almMinted
- `test_open_postsCollateral` — debts[user].collateralALM == almMinted
- `test_open_recordsStake` — all 4 fields correct: depositedVolatile, almHeld, stableDebt, openedAt
- `test_open_updatesPoolAggregates` — poolTotalDepositsVolatile += amount, poolUserCount += 1
- `test_open_emitsPositionOpened`
- `test_open_minALMslippage` — almMinted < minALM → revert
- `test_open_poolNotLiveReverts`
- `test_open_existingPositionReverts`
- `test_open_zeroAmountReverts`
- `test_open_insufficientCDPliquidityReverts`

#### close
- `test_close_unlocksCollateral` — CDP collateral zeroed
- `test_close_removesLiquidityFromALM` — ALM totalSupply decreases
- `test_close_repaysDebt` — CDP debt zeroed, poolBorrowed decreases
- `test_close_transfersNetVolatileToUser` — alice WETH increases
- `test_close_swapsIfStableInsufficient` — if gotB < debt, some gotA swapped to cover
- `test_close_deletesStake` — all 4 fields zeroed
- `test_close_updatesPoolAggregates` — deposits decreased, user count decreased
- `test_close_emitsPositionClosed`
- `test_close_noPositionReverts`
- `test_close_minVolatileOutSlippage` — net < min → revert

#### topUp
- `test_topUp_pullsTokensFromUser`
- `test_topUp_increasesCollateral` — stake.almHeld and debts[user].collateralALM increase
- `test_topUp_improvesHealthFactor` — crAfter > crBefore
- `test_topUp_emitsCollateralBoosted`
- `test_topUp_noPositionReverts`

#### payDown
- `test_payDown_reducesDebt` — stake.stableDebt decreases
- `test_payDown_pullsUSDC` — user USDC balance decreases
- `test_payDown_capsAtTotalDebt` — paying more than owed → only deducts actual debt
- `test_payDown_improvesHealthFactor`
- `test_payDown_emitsDebtReduced`
- `test_payDown_noPositionReverts`

---

### 19.11 Full Protocol Flow Tests (Real Trades)

**File:** `test/integration/FullFlow.t.sol`

- `test_openAndClose_noPriceChange_returnsApproximateDeposit` — deposit 1 WETH, close immediately, get ≈1 WETH back. Checks 25+ state variables after open, 15+ after close.
- `test_openThenGenerateFees_lpEarnsProfit` — deposit, generate $500k real trading volume on pool (≈$250 fees at 0.05%), verify fee split (CDP pending = 10%, treasury = 5%, vault = 85%), verify ALM price increased, close and confirm alice WETH > 1 WETH deposited.
- `test_priceDropCausesImpermanentLoss` — deposit at $3000 ETH, sell 500 WETH to crash price ~20%, verify CR dropped but still above 120%, close and confirm alice got < 1 WETH back (IL loss).
- `test_priceRise_ilStillOccurs` — pump price ~15% with $300k USDC buy, verify CR improved above 200%, close and verify position unwound cleanly.
- `test_twoDepositors_proportionalFeeShare` — alice 1 WETH, bob 2 WETH, generate $1M volume, both close, bob profit ≈ 2× alice profit within 5%.
- `test_supplierEarnsFromTradingFees` — carol supplies 100k USDC, alice opens position, $500k volume, keeper rebalances + harvests, carol's redeemable USDC > 100k.
- `test_lateSupplier_fewerSharesPerUSDC` — carol supplies before fees, fees generated + harvested, dave supplies same amount after, dave gets fewer CDP shares per USDC than carol.
- `test_topUp_improvesCollateralRatio` — open, crash price, verify CR weakened, top up 0.5 WETH + 1000 USDC, verify CR improved, verify stake.almHeld increased.
- `test_payDown_reducesDebtAndImprovesHealth` — open, pay down half debt, verify debt halved, CR > 300% (from 200% with half debt), verify pool accounting.
- `test_fullLifecycle_multipleRoundsOfDepositFeeWithdraw` — round 1: alice deposit→fees→withdraw, verify protocol clean. Round 2: bob deposit→crash→withdraw. Verify carol can fully redeem CDP shares at end.
- `test_systemInvariant_afterComplexFlow` — 2 depositors + 2 suppliers, fees + rebalance + harvest. Verify: individual debt sum == totalOwed == poolBorrowed, individual collateral sum == totalCollateral, available + borrowed == deposits.

---

### 19.12 Rebalance Scenario Tests (Real Price Movements)

**File:** `test/integration/Rebalance.t.sol`

- `test_passiveRebalance_repositionsAroundNewTick` — pump price $200k USDC, rebalance, verify new ranges centered on new tick (not old), anchorTick updated, timestamp updated.
- `test_passiveRebalance_collectsAndSplitsFees` — generate $1M volume, verify grossPendingFees > 0, rebalance, verify cdpOwed and treasuryOwed increased by correct portions.
- `test_passiveRebalance_allThreeRangesHaveLiquidity` — after rebalance: wide > 0, base > 0, limit ≥ 0.
- `test_passiveRebalance_wideRangeGetsCorrectWeight` — wideLiq < baseLiq (30% weight < remaining 70%).
- `test_passiveRebalance_conservesValue` — totalValueUSD before ≈ after within 0.5%.
- `test_rebalance_beforeCooldown_reverts` — rebalance, immediately again → revert.
- `test_rebalance_afterCooldown_succeeds` — wait cooldown, move tick → succeeds.
- `test_rebalance_tickNotMoved_reverts` — tiny trade that barely moves tick → revert.
- `test_rebalance_twapDeviation_reverts` — massive swap pushing spot far from TWAP → revert.
- `test_rebalance_onlyKeeper_reverts` — alice/nobody calling → revert.
- `test_rebalance_cooldownRemaining_tracksCorrectly` — full → half → zero over time.
- `test_multipleRebalances_feesAccumulateCorrectly` — 3 cycles of generate+rebalance, CDP fees accumulate, harvest zeroes owed.
- `test_rebalance_priceDownThenUp_rangesTrack` — drop price → rebalance → anchor down; pump price → rebalance → anchor up; verify current tick within wide range.
- `test_drainCdpFees_onlyCallableByLending` — non-lending reverts.
- `test_drainTreasuryFees_transfersTokens` — admin drains, verify WETH + USDC sent to treasury address, owed zeroed.

---

### 19.13 Liquidation Scenario Tests (Real Price Crashes)

**File:** `test/integration/Liquidation.t.sol`

- `test_healthFactor_startsAbove200percent` — at entry: CR ≈ 20000 bps, hf > 1e18, not liquidatable.
- `test_healthFactor_decreasesWithPriceDrop` — sell 200 WETH to crash ~15%, verify CR and HF both decreased but still above threshold.
- `test_healthFactor_becomesLiquidatableOnLargeDrop` — sell 2000 WETH for massive crash, verify CR < 12000, hf < 1e18, liquidatable = true.
- `test_liquidate_healthyPosition_reverts` — at 200% CR, eve's liquidate call reverts.
- `test_partialLiquidation_reducesDebtAndCollateral` — crash price, eve repays 25% of debt, verify: debt reduced exactly, collateral reduced (with bonus), eve spent USDC and received ALM, liquidator received more value than paid (5% bonus).
- `test_partialLiquidation_capsAtMaxPortionOfDebt` — try to repay 100% → capped at 50%, position survives.
- `test_partialLiquidation_positionHealthImproves` — CR and HF both improve after liquidation.
- `test_sequentialLiquidations_graduallyUnwindPosition` — up to 10 rounds of partial liquidation until debt = 0 or health recovers above threshold.
- `test_badDebt_collateralWorthLessThanDebt` — extreme crash (5000 WETH sold), collateral value < debt, all collateral seized, remaining debt = bad debt, CDP totalAssets and carol's share value decrease.
- `test_liquidation_updatesPoolAccounting` — after liquidation: poolBorrowed decreased, poolAvailable increased, totalOwed decreased, totalCollateral decreased, available + borrowed == deposits invariant holds.
- `test_liquidationTriggerPrice_isReasonable` — liqPrice < currentPrice for healthy position, liqPrice > 0.
- `test_maxRepayable_matchesMaxLiquidationClose` — equals debt × 50%.
- `test_maxRepayable_zeroForHealthyPosition`
- `test_selfLiquidation_isAllowed` — alice liquidates herself, debt reduces.
- `test_topUp_preventsLiquidation` — drop price, add emergency collateral, verify no longer liquidatable, eve's liquidate reverts.
- `test_payDown_preventsLiquidation` — drop price, repay 40% debt, verify CR improved.
- `test_liquidation_worksRegardlessOfRebalanceCooldown` — crash during cooldown, liquidation still works.
- `test_liquidateAlice_bobUnaffected` — bob's almHeld, stableDebt, CDP collateral, and CDP debt all unchanged after alice is liquidated.

---

### 19.14 Multi-Pool Tests

**File:** `test/integration/MultiPool.t.sol`

- `test_twoPoolsRegistered` — register WETH/USDC + another pool, both in getAllPoolIds().
- `test_depositToBothPools` — alice in pool1, bob in pool2, independent positions.
- `test_crossPoolIsolation` — activity in pool1 doesn't affect pool2 ALM, CDP, or users.
- `test_lensAggregatesAllPools` — protocolSnapshot TVL = sum of both pools.
- `test_separateCDPperPool` — independent suppliers and utilization.
- `test_sameUserBothPools` — alice in both → allStakes returns 2 entries.
- `test_closeOneKeepOther` — alice closes pool1, pool2 untouched.

---

### 19.15 Access Control Tests

**File:** `test/unit/AccessControl.t.sol`

For EVERY protected function, verify the correct role is required and non-holders revert:

- AzothALM: `addLiquidity` (anyone), `removeLiquidity` (anyone), `executeRebalance` (KEEPER only), `executeSwapRebalance` (KEEPER), `drainCdpFees` (CDP only), `drainTreasuryFees` (ADMIN), `emergencyExitPool` (GUARDIAN)
- AzothCDP: `deposit/withdraw` (anyone), `openDebt/lockCollateral/settleDebt/unlockCollateral/boostCollateral` (HUB only), `seize` (anyone), `harvestFees` (KEEPER), `pause` (GUARDIAN), `unpause` (ADMIN)
- AzothHub: `open/close/reduce/topUp/payDown/liquidate` (anyone), `launchPool` (ADMIN)
- AzothConfig: all setters (ADMIN), `registerPool` (ADMIN)
- Role management: `grantRole` (DEFAULT_ADMIN only), `revokeRole` (DEFAULT_ADMIN only)

---

### 19.16 Upgradeability Tests

**File:** `test/unit/Upgradeability.t.sol`

- `test_upgrade_config_onlyUpgraderRole` — non-UPGRADER reverts
- `test_upgrade_config_preservesState` — all state variables same after upgrade to V2
- `test_upgrade_alm_preservesState` — positions, balances, supply preserved
- `test_upgrade_cdp_preservesState` — deposits, debts, shares preserved
- `test_upgrade_hub_preservesState` — all stakes preserved
- `test_upgrade_newVariableInGap` — V2 adds uint256 (gap reduced by 1) → works
- `test_upgrade_cannotReinitialize` — initialize() after upgrade reverts

---

### 19.17 Pause & Emergency Tests

**File:** `test/unit/Emergency.t.sol`

- `test_pause_alm_blocksDeposits` — addLiquidity reverts when paused
- `test_pause_alm_allowsWithdrawals` — removeLiquidity still works (users can exit)
- `test_pause_cdp_blocksSupplierDeposits`
- `test_pause_cdp_allowsSupplierWithdrawals`
- `test_pause_hub_blocksOpen`
- `test_pause_hub_allowsClose`
- `test_emergency_exitPool_removesAllLiquidity` — all 3 ranges at 0
- `test_emergency_exitPool_usersCanStillWithdraw` — from idle balances
- `test_emergency_exitPool_feesSplitCorrectly`
- `test_unpause_resumesNormalOperations`

---

### 19.18 Edge Case & Boundary Tests

**File:** `test/unit/EdgeCases.t.sol`

- `test_edge_depositOneWei` — reverts or mints 0 shares
- `test_edge_withdrawAllExceptSeedLock` — SEED_LOCK remains
- `test_edge_priceAtMinTick` — ranges valid, no overflow
- `test_edge_priceAtMaxTick` — ranges valid, no overflow
- `test_edge_zeroLiquidityInAllRanges` — extreme move puts all ranges out of range, deposits/withdrawals work on idle
- `test_edge_flashLoanAttack_shareInflation` — first depositor + donation, SEED_LOCK blocks
- `test_edge_frontRunFirstDeposit` — attacker donates before first deposit, mitigated
- `test_edge_twapInsufficientObservations` — pool has fewer observations than window → reverts or uses available
- `test_edge_staleOraclePrice` — Chainlink hasn't updated → revert
- `test_edge_negativeOraclePrice` — mock returns negative → revert
- `test_edge_cdpUtilization100percent` — all borrowed → no new borrows, suppliers can't withdraw
- `test_edge_verySmallCollateralRatio` — 120.01% → not liquidatable, 119.99% → liquidatable
- `test_edge_zeroFeeBps` — all fees stay in ALM, share price increases fully
- `test_edge_closeWithZeroDebt` — if user paid down all debt, close just returns collateral

---

### 19.19 Invariant (Stateful Fuzz) Tests

**File:** `test/invariant/SystemInvariant.t.sol`

A handler contract randomly calls these 12 actions with random parameters:
`handler_supplyUsdc`, `handler_openPosition`, `handler_closePosition`, `handler_topUp`, `handler_payDown`, `handler_generateFees` (real round-trip swaps), `handler_crashPrice` (sells WETH), `handler_pumpPrice` (buys WETH), `handler_advanceTime`, `handler_rebalance`, `handler_harvest`, `handler_liquidate`.

After EVERY action, these 7 invariants are checked:

1. **Debt tracking** — Σ debts[user].owedStable == totalOwedStable == poolBorrowed
2. **Collateral tracking** — Σ debts[user].collateralALM == totalCollateralALM
3. **Pool accounting** — poolAvailable + poolBorrowed == poolDeposits (always)
4. **ALM supply backing** — supply > 0 implies totalHoldings > 0 (no empty vault with shares)
5. **No phantom ALM** — CDP ALM balance == totalCollateralALM (no untracked tokens)
6. **No orphaned debt** — debt > 0 implies collateral > 0 for every user
7. **CDP solvency** — totalAssets ≥ 0 (non-negative)

Ghost variables track cumulative open/close/rebalance/liquidation counts for debugging.

---

### 19.20 Fuzz Tests

**File:** `test/fuzz/`

- `testFuzz_deposit_anyAmountProducesValidShares(uint256 amount)` — bound(0.001 ETH, 1000 ETH), almHeld > 0
- `testFuzz_deposit_borrowMatchesDepositValue(uint256 amount)` — borrowStable ≈ amount × ethPrice within 2%
- `testFuzz_withdraw_neverReturnsMoreThanDeposited(uint256 amount)` — deposit + immediate close → returned ≤ deposited
- `testFuzz_priceMove_healthFactorCalculation(uint256 newPrice)` — bound($100, $50,000), verify hf matches formula
- `testFuzz_priceMove_liquidationThreshold(uint256 dropBps)` — drop price → check liquidatable matches expected
- `testFuzz_feeSplit_alwaysSumsToGross(uint128 grossFee)` — cdpCut + treasuryCut + vaultCut == grossFee within 1 wei
- `testFuzz_liquidation_seizeAmountCorrect(uint256 repayAmount, uint256 price)` — almTaken matches formula
- `testFuzz_liquidation_neverSeizeMoreThanCollateral(uint256 repayAmount)` — almTaken ≤ user's total collateral
- `testFuzz_tokenMath_roundTrip(uint256 amount, uint8 decimals)` — denormalize(normalize(x)) ≤ x, diff ≤ 1
- `testFuzz_tokenMath_toFromUSD(uint256 amount, uint256 price, uint8 dec)` — fromUSD(toUSD(x)) ≈ x

---

### 19.21 Security / Attack Vector Tests

**File:** `test/security/AttackVectors.t.sol`

- `test_attack_shareInflation_firstDepositor` — deposit 0.001 WETH, donate 10 WETH + 30k USDC to ALM, alice deposits 1 WETH. Alice MUST get non-zero shares and roughly proportional shares (SEED_LOCK prevents the attack).
- `test_attack_cdpShareInflation` — deposit 1 wei USDC, donate 100k USDC, carol supplies 50k. Carol gets meaningful shares, redeemable ≈ 50k.
- `test_attack_sandwichRebalance` — pump price $3M USDC, attempt rebalance → TWAP deviation check blocks it.
- `test_attack_flashDepositWithdraw_noProfit` — attacker deposits 50 WETH, immediately closes → attacker's WETH ≤ starting amount.
- `test_attack_inflatedCollateralViaPriceManip` — pump Uniswap spot dramatically, open position → borrow based on Chainlink (~$3000), not manipulated spot.
- `test_attack_drainCDPLiquidity` — 200 WETH deposit on 500k pool → revert (insufficient liquidity / utilization cap).
- `test_attack_donationToALM` — donate tokens to ALM → idle balance increases, share price increases (benefits existing holders, not exploitable since donator doesn't benefit).
- `test_attack_selfLiquidationNotProfitable` — open position, crash price, self-liquidate. Bonus comes from user's own collateral, so no net profit.
- `test_attack_cannotModifyOthersPosition` — attacker calls hub.close() → operates on attacker's own position (which doesn't exist → revert). Alice untouched.

---

### 19.22 Event Emission Tests

**File:** `test/unit/Events.t.sol`

For EVERY event across all contracts, one test verifying correct emission with correct indexed and non-indexed parameters:

- AzothConfig: `PoolRegistered`, `PoolStatusChanged`, `ParamUpdated` (per setter), `KeeperSet`, `SwapRouterSet`
- AzothALM: `LiquidityAdded`, `LiquidityRemoved`, `RangesUpdated`, `FeeSplit` (per range), `RebalanceExecuted` (passive + active), `CdpFeesDrained`, `TreasuryFeesDrained`, `EmergencyExit`, `BalanceSnapshot`
- AzothCDP: `StableSupplied`, `StableRedeemed`, `DebtOpened`, `DebtSettled`, `CollateralLocked`, `CollateralUnlocked`, `CollateralBoosted`, `PositionSeized`, `BadDebt`, `FeesHarvested`
- AzothHub: `PositionOpened`, `PositionClosed`, `PositionReduced`, `CollateralBoosted`, `DebtReduced`, `LiquidationTriggered`, `PoolLaunched`

Each test: verify event emitted, verify indexed params, verify non-indexed params match state changes, verify event order when multiple events in one tx.

---

### 19.23 Gas Benchmarks

**File:** `test/gas/GasBenchmark.t.sol`

Measure and log gas for each user-facing operation to track regressions:

- `test_gas_open` — hub.open() full flow
- `test_gas_close` — hub.close() full unwind
- `test_gas_topUp` — hub.topUp()
- `test_gas_payDown` — hub.payDown()
- `test_gas_passiveRebalance` — engine.executeRebalance()
- `test_gas_activeRebalance` — engine.executeSwapRebalance()
- `test_gas_liquidation` — cdp.seize()
- `test_gas_cdpDeposit` — cdp.deposit() (ERC4626)
- `test_gas_cdpWithdraw` — cdp.withdraw()
- `test_gas_harvestFees` — cdp.harvestFees()
- `test_gas_lensProtocolSnapshot` — lens.protocolSnapshot()
- `test_gas_lensUserPortfolio` — lens.userPortfolio()

---

### Test Count Summary

| Category | File | Approx Tests |
|---|---|---|
| AzothConfig | unit/AzothConfig.t.sol | ~120 |
| EngineRanges | unit/EngineRanges.t.sol | ~35 |
| TokenMath | unit/TokenMath.t.sol | ~30 |
| PriceFetcher | unit/PriceFetcher.t.sol | ~10 |
| EngineCore | unit/EngineCore.t.sol | ~30 |
| EngineRebalancer | unit/EngineRebalancer.t.sol | ~25 |
| EngineViewer | unit/EngineViewer.t.sol | ~30 |
| LendingCore | unit/LendingCore.t.sol | ~45 |
| LendingViewer | unit/LendingViewer.t.sol | ~25 |
| HubActions | unit/HubActions.t.sol | ~35 |
| Full Flows | integration/FullFlow.t.sol | ~11 |
| Rebalance | integration/Rebalance.t.sol | ~15 |
| Liquidation | integration/Liquidation.t.sol | ~20 |
| Multi-Pool | integration/MultiPool.t.sol | ~7 |
| Access Control | unit/AccessControl.t.sol | ~30 |
| Upgradeability | unit/Upgradeability.t.sol | ~7 |
| Emergency | unit/Emergency.t.sol | ~10 |
| Edge Cases | unit/EdgeCases.t.sol | ~15 |
| Invariant | invariant/SystemInvariant.t.sol | 7 invariants + handler |
| Fuzz | fuzz/*.t.sol | ~10 |
| Security | security/AttackVectors.t.sol | ~10 |
| Events | unit/Events.t.sol | ~40 |
| Gas | gas/GasBenchmark.t.sol | ~12 |
| **TOTAL** | | **~620+ tests** |
