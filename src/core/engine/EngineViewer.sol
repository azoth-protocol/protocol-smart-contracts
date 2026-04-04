// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { IEngineViewer } from "../../interfaces/IEngineViewer.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";
import { AzothALMLib } from "./libs/AzothALMLib.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";

/// @title EngineViewer — All ALM read functions (not proxied, cheaply redeployable)
contract EngineViewer is IEngineViewer {
    IAzothALM public immutable engine;
    IUniswapV3Pool public immutable uniPool;
    IAzothConfig public immutable config;
    bytes32 public immutable poolId;

    /// @notice Sets immutable references to the ALM engine, Uniswap pool, and config
    constructor(address _engine, address _uniPool, address _config, bytes32 _poolId) {
        engine = IAzothALM(_engine);
        uniPool = IUniswapV3Pool(_uniPool);
        config = IAzothConfig(_config);
        poolId = _poolId;
    }

    // ── Internal helpers ─────────────────────────────────────

    /// @notice Fetches the pool configuration entry from the config contract
    function _pool() internal view returns (IAzothConfig.PoolEntry memory) {
        return config.getPool(poolId);
    }

    /// @notice Reads total holdings from the engine (excludes uncollected fees)
    function _totalHoldingsView() internal view returns (uint256 totalA, uint256 totalB) {
        return engine.totalHoldings();
    }

    /// @notice Reads total holdings from the engine including the vault's pending fee share
    function _totalHoldingsWithFeesView() internal view returns (uint256 totalA, uint256 totalB) {
        return engine.totalHoldingsWithFees();
    }

    /// @notice Returns the ALM token total supply
    function _supply() internal view returns (uint256) {
        return IERC20(address(engine)).totalSupply();
    }

    // ── Token balances ──────────────────────────────────────
    /// @notice Returns combined tokenA and tokenB across all positions and idle balances
    function totalHoldings(bool /* roundUp */ ) external view override returns (uint256 totalA, uint256 totalB) {
        return _totalHoldingsView();
    }

    /// @notice Returns undeployed tokenA balance (excluding reserved fees)
    function idleBalanceA() external view override returns (uint256) {
        IAzothConfig.PoolEntry memory p = _pool();
        uint256 bal = IERC20(p.volatile).balanceOf(address(engine));
        uint256 reserved = uint256(engine.treasuryOwedA()) + uint256(engine.cdpOwedA());
        return bal > reserved ? bal - reserved : 0;
    }

    /// @notice Returns undeployed tokenB balance (excluding reserved fees)
    function idleBalanceB() external view override returns (uint256) {
        IAzothConfig.PoolEntry memory p = _pool();
        uint256 bal = IERC20(p.stable).balanceOf(address(engine));
        uint256 reserved = uint256(engine.treasuryOwedB()) + uint256(engine.cdpOwedB());
        return bal > reserved ? bal - reserved : 0;
    }

    /// @notice Returns tokenA/tokenB amounts in a specific tick range position
    function rangeHoldings(int24 lower, int24 upper, bool roundUp) external view override returns (uint256, uint256) {
        bytes32 key = keccak256(abi.encodePacked(address(engine), lower, upper));
        (uint128 liquidity,,,,) = uniPool.positions(key);
        if (liquidity == 0) return (0, 0);
        return AzothALMLib.positionTokens(uniPool, lower, upper, liquidity, roundUp);
    }

    // ── Position info ───────────────────────────────────────
    /// @notice Returns the current wide, base, and limit tick boundaries
    function activeRanges() external view override returns (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) {
        wL = engine.wLower();
        wU = engine.wUpper();
        bL = engine.bLower();
        bU = engine.bUpper();
        lL = engine.lLower();
        lU = engine.lUpper();
    }

    /// @notice Returns the liquidity amounts deployed in wide, base, and limit ranges
    function rangeLiquidities() external view override returns (uint128 wideLiq, uint128 baseLiq, uint128 limitLiq) {
        (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) =
            (engine.wLower(), engine.wUpper(), engine.bLower(), engine.bUpper(), engine.lLower(), engine.lUpper());
        bytes32 key;
        key = keccak256(abi.encodePacked(address(engine), wL, wU));
        (wideLiq,,,,) = uniPool.positions(key);
        key = keccak256(abi.encodePacked(address(engine), bL, bU));
        (baseLiq,,,,) = uniPool.positions(key);
        key = keccak256(abi.encodePacked(address(engine), lL, lU));
        (limitLiq,,,,) = uniPool.positions(key);
    }

    /// @notice Returns the current tick from the Uniswap pool
    function currentTick() external view override returns (int24) {
        (, int24 tick,,,,,) = uniPool.slot0();
        return tick;
    }

    /// @notice Returns the current sqrtPriceX96 from the Uniswap pool
    function currentSqrtPrice() external view override returns (uint160) {
        (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
        return sqrtPriceX96;
    }

    // ── ALM token pricing ───────────────────────────────────
    /// @notice Returns the ALM token price in USD (18 decimals) using Chainlink feeds
    function tokenPriceUSD() external view override returns (uint256) {
        (uint256 holdA, uint256 holdB) = _totalHoldingsWithFeesView();
        uint256 supply = _supply();
        if (supply == 0) return 0;

        IAzothConfig.PoolEntry memory p = _pool();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 valueA = TokenMath.normalize(holdA, p.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdB, p.decimalsStable) * stabPrice / 1e18;

        return (valueA + valueB) * 1e18 / supply;
    }

    /// @notice Returns the ALM token price denominated in tokenA (18 decimals)
    function tokenPriceInA() external view override returns (uint256) {
        (uint256 holdA, uint256 holdB) = _totalHoldingsWithFeesView();
        uint256 supply = _supply();
        if (supply == 0) return 0;
        IAzothConfig.PoolEntry memory p = _pool();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 totalValueA = holdA + TokenMath.denormalize(TokenMath.normalize(holdB, p.decimalsStable) * stabPrice / volPrice, p.decimalsVolatile);
        return totalValueA * 1e18 / supply;
    }

    /// @notice Returns the ALM token price denominated in tokenB (18 decimals)
    function tokenPriceInB() external view override returns (uint256) {
        (uint256 holdA, uint256 holdB) = _totalHoldingsWithFeesView();
        uint256 supply = _supply();
        if (supply == 0) return 0;
        IAzothConfig.PoolEntry memory p = _pool();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 totalValueB = holdB + TokenMath.denormalize(TokenMath.normalize(holdA, p.decimalsVolatile) * volPrice / stabPrice, p.decimalsStable);
        return totalValueB * 1e18 / supply;
    }

    /// @notice Returns the total vault value in USD (18 decimals) using Chainlink feeds
    function totalValueUSD() external view override returns (uint256) {
        (uint256 holdA, uint256 holdB) = _totalHoldingsWithFeesView();
        IAzothConfig.PoolEntry memory p = _pool();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 valueA = TokenMath.normalize(holdA, p.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdB, p.decimalsStable) * stabPrice / 1e18;

        return valueA + valueB;
    }

    /// @notice Returns total ALM tokens minted (same as ERC20 totalSupply)
    function totalMinted() external view override returns (uint256) {
        return IERC20(address(engine)).totalSupply();
    }

    // ── Fee info ────────────────────────────────────────────
    /// @notice Returns total uncollected trading fees across all ranges
    function grossPendingFees() external view override returns (uint128 feeA, uint128 feeB) {
        (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) =
            (engine.wLower(), engine.wUpper(), engine.bLower(), engine.bUpper(), engine.lLower(), engine.lUpper());
        (uint128 a1, uint128 b1) = AzothALMLib.pendingFees(uniPool, address(engine), wL, wU);
        (uint128 a2, uint128 b2) = AzothALMLib.pendingFees(uniPool, address(engine), bL, bU);
        (uint128 a3, uint128 b3) = AzothALMLib.pendingFees(uniPool, address(engine), lL, lU);
        feeA = a1 + a2 + a3;
        feeB = b1 + b2 + b3;
    }

    /// @notice Returns the CDP's share of uncollected pending fees
    function cdpPendingFees() external view override returns (uint128 feeA, uint128 feeB) {
        (uint128 grossA, uint128 grossB) = this.grossPendingFees();
        uint16 cdpBps = config.cdpFeeShareBps();
        feeA = uint128(uint256(grossA) * cdpBps / 10000);
        feeB = uint128(uint256(grossB) * cdpBps / 10000);
    }

    /// @notice Returns the treasury's share of uncollected pending fees
    function treasuryPendingFees() external view override returns (uint128 feeA, uint128 feeB) {
        (uint128 grossA, uint128 grossB) = this.grossPendingFees();
        uint16 protoBps = config.protocolFeeShareBps();
        feeA = uint128(uint256(grossA) * protoBps / 10000);
        feeB = uint128(uint256(grossB) * protoBps / 10000);
    }

    /// @notice Returns the vault depositors' share of uncollected pending fees
    function vaultPendingFees() external view override returns (uint128 feeA, uint128 feeB) {
        (uint128 grossA, uint128 grossB) = this.grossPendingFees();
        (uint128 cdpA, uint128 cdpB) = this.cdpPendingFees();
        (uint128 trA, uint128 trB) = this.treasuryPendingFees();
        feeA = grossA - cdpA - trA;
        feeB = grossB - cdpB - trB;
    }

    /// @notice Returns already-collected fees owed to the CDP (awaiting drain)
    function cdpOwedFees() external view override returns (uint128 owedA, uint128 owedB) {
        owedA = engine.cdpOwedA();
        owedB = engine.cdpOwedB();
    }

    /// @notice Returns already-collected fees owed to the treasury (awaiting drain)
    function treasuryOwedFees() external view override returns (uint128 owedA, uint128 owedB) {
        owedA = engine.treasuryOwedA();
        owedB = engine.treasuryOwedB();
    }

    // ── Rebalance state ─────────────────────────────────────
    /// @notice Returns the tick at which the last rebalance was anchored
    function anchorTick() external view override returns (int24) {
        return engine.anchorTick();
    }

    /// @notice Returns the block timestamp of the last rebalance
    function lastRebalanceTimestamp() external view override returns (uint48) {
        return engine.lastRebalanceAt();
    }

    /// @notice Returns seconds remaining before a rebalance is allowed (0 if ready)
    function cooldownRemaining() external view override returns (uint256) {
        uint48 last = engine.lastRebalanceAt();
        if (last == 0) return 0;
        uint32 cooldown = config.rebalanceCooldownSeconds();
        uint256 readyAt = uint256(last) + cooldown;
        if (block.timestamp >= readyAt) return 0;
        return readyAt - block.timestamp;
    }

    /// @notice Checks if a rebalance can execute (cooldown elapsed and sufficient tick movement)
    function isRebalanceReady() external view override returns (bool ready, string memory reason) {
        // Check cooldown
        uint48 last = engine.lastRebalanceAt();
        if (last > 0) {
            uint32 cooldown = config.rebalanceCooldownSeconds();
            if (block.timestamp < uint256(last) + cooldown) {
                return (false, "COOLDOWN");
            }
        }

        // Check tick movement
        (, int24 tick,,,,,) = uniPool.slot0();
        int24 anchor = engine.anchorTick();
        int24 minMove = config.minTickMovement();
        int24 delta = tick - anchor;
        if (delta < 0) delta = -delta;
        if (delta < minMove) {
            return (false, "INSUFFICIENT_TICK_MOVE");
        }

        return (true, "");
    }

    /// @notice Returns the TWAP tick over the configured observation window
    function twapTick() external view override returns (int24) {
        uint32 window = config.twapWindowSeconds();
        if (window == 0) return 0;
        return PriceFetcher.twapTick(uniPool, window);
    }

    // ── Deposit preview ─────────────────────────────────────
    /// @notice Simulates a deposit and returns expected ALM shares minted and tokens used
    function previewDeposit(uint256 maxA, uint256 maxB) external view override returns (uint256 willMint, uint256 willUseA, uint256 willUseB) {
        uint256 supply = _supply();
        if (supply == 0) {
            willUseA = maxA;
            willUseB = maxB;
            (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
            uint256 valueInB = AzothALMLib.toValueB(willUseA, sqrtPriceX96) + willUseB;
            IAzothConfig.PoolEntry memory p = _pool();
            uint256 raw = valueInB * (10 ** (18 - p.decimalsStable));
            uint256 _seedLock = p.decimalsVolatile > 6 ? 10 ** (p.decimalsVolatile - 6) : 1;
            willMint = raw > _seedLock ? raw - _seedLock : 0;
            return (willMint, willUseA, willUseB);
        }
        (uint256 totalA, uint256 totalB) = _totalHoldingsView();
        if (totalA == 0 && totalB == 0) return (0, 0, 0);
        if (totalA == 0) {
            willUseB = maxB;
            willMint = FullMath.mulDiv(supply, willUseB, totalB);
        } else if (totalB == 0) {
            willUseA = maxA;
            willMint = FullMath.mulDiv(supply, willUseA, totalA);
        } else {
            uint256 requiredB = FullMath.mulDiv(maxA, totalB, totalA);
            if (requiredB <= maxB) {
                willUseA = maxA;
                willUseB = requiredB;
            } else {
                willUseB = maxB;
                willUseA = FullMath.mulDiv(maxB, totalA, totalB);
            }
            uint256 mintA = FullMath.mulDiv(supply, willUseA, totalA);
            uint256 mintB = FullMath.mulDiv(supply, willUseB, totalB);
            willMint = mintA < mintB ? mintA : mintB;
        }
    }

    /// @notice Simulates a withdrawal and returns expected tokenA/tokenB received
    function previewWithdraw(uint256 burnAmount) external view override returns (uint256 willGetA, uint256 willGetB) {
        uint256 supply = _supply();
        if (supply == 0) return (0, 0);
        (uint256 totalA, uint256 totalB) = _totalHoldingsView();
        willGetA = FullMath.mulDiv(totalA, burnAmount, supply);
        willGetB = FullMath.mulDiv(totalB, burnAmount, supply);
    }

    /// @notice Returns the current tokenB-per-tokenA ratio required for deposits (18 decimals)
    function depositRatio() external view override returns (uint256 bPerA) {
        (uint256 totalA, uint256 totalB) = _totalHoldingsView();
        if (totalA == 0) return 0;
        bPerA = totalB * 1e18 / totalA;
    }
}
