// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";

library AzothALMLib {
    using SafeERC20 for IERC20;

    // ═══════════════════════════════════════════════════════════════
    //  CONSTANTS
    // ═══════════════════════════════════════════════════════════════

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q128 = 1 << 128;

    // ═══════════════════════════════════════════════════════════════
    //  ERRORS
    // ═══════════════════════════════════════════════════════════════

    error CooldownActive();
    error InsufficientTickMove();
    error InvalidRouter();
    error SwapFailed();
    error SlippageSwap();
    error TwapDeviation();

    // ═══════════════════════════════════════════════════════════════
    //  STRUCTS
    // ═══════════════════════════════════════════════════════════════

    struct RangeResult {
        int24 wL;
        int24 wU;
        int24 bL;
        int24 bU;
        int24 bidL;
        int24 bidU;
        int24 askL;
        int24 askU;
    }

    struct SwapInstruction {
        bool sellA;
        uint256 sellAmount;
        address router;
        bytes routerPayload;
        uint256 minReceived;
    }

    struct ALMState {
        IAzothConfig config;
        bytes32 poolId;
        IUniswapV3Pool uniPool;
        IERC20 tokenA;
        IERC20 tokenB;
        uint8 decimalsA;
        uint8 decimalsB;
        int24 maxUsableTick;
        int24 wLower;
        int24 wUpper;
        int24 bLower;
        int24 bUpper;
        int24 lLower;
        int24 lUpper;
        int24 anchorTick;
        uint48 lastRebalanceAt;
        uint128 treasuryOwedA;
        uint128 treasuryOwedB;
        uint128 cdpOwedA;
        uint128 cdpOwedB;
        uint256 supplyCap;
    }

    // ═══════════════════════════════════════════════════════════════
    //  EXTERNAL — Rebalance
    // ═══════════════════════════════════════════════════════════════

    /// @notice Drains all positions, splits fees, rebuilds ranges, and redeploys liquidity
    function executeRebalance(ALMState storage s) external {
        _validatePreconditions(s);
        (,, uint256 feesA, uint256 feesB) = _drainAll(s);
        _splitFees(s, feesA, feesB);
        (, int24 tick,,,,,) = s.uniPool.slot0();
        _buildAndSetRanges(s, tick);
        _deployAll(s);
    }

    /// @notice Drains positions, executes a token swap via router, then rebuilds and redeploys
    function executeSwapRebalance(ALMState storage s, SwapInstruction calldata ix) external {
        _validatePreconditions(s);
        if (!s.config.swapRouter(ix.router)) revert InvalidRouter();
        (,, uint256 feesA, uint256 feesB) = _drainAll(s);
        _splitFees(s, feesA, feesB);
        _executeSwap(s, ix);
        (, int24 tick,,,,,) = s.uniPool.slot0();
        _buildAndSetRanges(s, tick);
        _deployAll(s);
        _checkTwapDeviation(s);
    }

    // ═══════════════════════════════════════════════════════════════
    //  EXTERNAL — Called from AzothALM
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns total tokenA and tokenB across all ranges and idle balances
    function totalHoldings(ALMState storage s) external view returns (uint256 totalA, uint256 totalB) {
        (uint256 wA, uint256 wB) = _rangeTokens(s, s.wLower, s.wUpper);
        (uint256 bA, uint256 bB) = _rangeTokens(s, s.bLower, s.bUpper);
        (uint256 lA, uint256 lB) = _rangeTokens(s, s.lLower, s.lUpper);
        (uint256 idleA, uint256 idleB) = _idleBalances(s);
        totalA = wA + bA + lA + idleA;
        totalB = wB + bB + lB + idleB;
    }

    /// @notice Burns all liquidity from wide, base, and limit ranges and collects tokens
    function drainAll(ALMState storage s) external returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        return _drainAll(s);
    }

    /// @notice Allocates collected fees to CDP and treasury buckets based on config BPS
    function splitFees(ALMState storage s, uint256 feesA, uint256 feesB) external {
        _splitFees(s, feesA, feesB);
    }

    /// @notice Mints liquidity into wide, base, and limit ranges from idle balances
    function deployAll(ALMState storage s) external {
        _deployAll(s);
    }

    /// @notice Computes new tick boundaries and writes them to state
    function buildAndSetRanges(ALMState storage s, int24 tick) external {
        _buildAndSetRanges(s, tick);
    }

    // ═══════════════════════════════════════════════════════════════
    //  EXTERNAL — Compute Removal (moved from AzothALM)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Computes tokenA/tokenB owed for burning ALM shares, withdrawing pro-rata from all ranges
    function computeRemoval(ALMState storage s, uint256 burnAmount, uint256 supply, uint256 feeShareSumBps) external returns (uint256 gotA, uint256 gotB) {
        {
            (uint256 idleA, uint256 idleB) = _idleBalances(s);
            gotA = FullMath.mulDiv(idleA, burnAmount, supply);
            gotB = FullMath.mulDiv(idleB, burnAmount, supply);
        }

        uint256[4] memory r = _withdrawAllRanges(s, burnAmount, supply);
        // r = [totalPosA, totalPosB, totalFeesA, totalFeesB]
        _splitFees(s, r[2], r[3]);

        unchecked {
            gotA += r[0] + FullMath.mulDiv(r[2] - FullMath.mulDiv(r[2], feeShareSumBps, 10_000), burnAmount, supply);
            gotB += r[1] + FullMath.mulDiv(r[3] - FullMath.mulDiv(r[3], feeShareSumBps, 10_000), burnAmount, supply);
        }
    }

    /// @notice Withdraws proportional liquidity from all three ranges and aggregates results
    function _withdrawAllRanges(ALMState storage s, uint256 burnAmount, uint256 supply) private returns (uint256[4] memory r) {
        (uint256 pA, uint256 pB, uint256 fA, uint256 fB) = _withdrawRange(s, s.wLower, s.wUpper, burnAmount, supply);
        r[0] = pA;
        r[1] = pB;
        r[2] = fA;
        r[3] = fB;

        (pA, pB, fA, fB) = _withdrawRange(s, s.bLower, s.bUpper, burnAmount, supply);
        r[0] += pA;
        r[1] += pB;
        r[2] += fA;
        r[3] += fB;

        (pA, pB, fA, fB) = _withdrawRange(s, s.lLower, s.lUpper, burnAmount, supply);
        r[0] += pA;
        r[1] += pB;
        r[2] += fA;
        r[3] += fB;
    }

    // ═══════════════════════════════════════════════════════════════
    //  INTERNAL VIEW — Range Helpers (used by AzothALM + EngineViewer)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns token balances minus reserved (owed) amounts, for view calls
    function idleBalancesView(IERC20 _tokenA, IERC20 _tokenB, uint256 reservedA, uint256 reservedB) external view returns (uint256 idleA, uint256 idleB) {
        uint256 balA = _tokenA.balanceOf(address(this));
        uint256 balB = _tokenB.balanceOf(address(this));
        idleA = balA > reservedA ? balA - reservedA : 0;
        idleB = balB > reservedB ? balB - reservedB : 0;
    }

    /// @notice Adds the vault's share of pending fees (excluding CDP and protocol) to holdings
    function applyVaultFeeShare(uint256 totalA, uint256 totalB, uint256 grossFeeA, uint256 grossFeeB, uint256 cdpFeeBps, uint256 protocolFeeBps)
        external
        pure
        returns (uint256, uint256)
    {
        uint256 vaultBps = 10000 - cdpFeeBps - protocolFeeBps;
        return (totalA + grossFeeA * vaultBps / 10000, totalB + grossFeeB * vaultBps / 10000);
    }

    /// @notice Returns token amounts held in a specific Uniswap range position (view-only)
    function rangeTokensView(IUniswapV3Pool pool, int24 lower, int24 upper) external view returns (uint256 amountA, uint256 amountB) {
        if (lower == upper) return (0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = pool.positions(key);
        if (liquidity == 0) return (0, 0);
        (amountA, amountB) = positionTokens(pool, lower, upper, liquidity, false);
    }

    /// @notice Computes tokenA/tokenB amounts for a given liquidity position at current price
    function positionTokens(IUniswapV3Pool pool, int24 lower, int24 upper, uint128 liquidity, bool roundUp)
        internal
        view
        returns (uint256 amountA, uint256 amountB)
    {
        (uint160 sqrtPriceX96, int24 tick,,,,,) = pool.slot0();

        uint160 sqrtA = TickMath.getSqrtRatioAtTick(lower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(upper);

        if (tick < lower) {
            amountA = _getAmount0(sqrtA, sqrtB, liquidity, roundUp);
        } else if (tick >= upper) {
            amountB = _getAmount1(sqrtA, sqrtB, liquidity, roundUp);
        } else {
            amountA = _getAmount0(sqrtPriceX96, sqrtB, liquidity, roundUp);
            amountB = _getAmount1(sqrtA, sqrtPriceX96, liquidity, roundUp);
        }
    }

    /// @notice Computes uncollected fees for a position without modifying state
    function pendingFees(IUniswapV3Pool pool, address owner, int24 lower, int24 upper) internal view returns (uint128 feeA, uint128 feeB) {
        bytes32 key = keccak256(abi.encodePacked(owner, lower, upper));

        (uint128 liquidity, uint256 feeGrowthInside0Last, uint256 feeGrowthInside1Last, uint128 tokensOwed0, uint128 tokensOwed1) = pool.positions(key);

        (uint256 feeGrowthInside0, uint256 feeGrowthInside1) = _feeGrowthInside(pool, lower, upper);

        unchecked {
            feeA = tokensOwed0 + uint128(FullMath.mulDiv(feeGrowthInside0 - feeGrowthInside0Last, liquidity, Q128));
            feeB = tokensOwed1 + uint128(FullMath.mulDiv(feeGrowthInside1 - feeGrowthInside1Last, liquidity, Q128));
        }
    }

    /// @notice Sums uncollected fees across all three ranges (wide, base, limit)
    function grossPendingFees(IUniswapV3Pool pool, address owner, int24 _wLower, int24 _wUpper, int24 _bLower, int24 _bUpper, int24 _lLower, int24 _lUpper)
        external
        view
        returns (uint256 grossFeeA, uint256 grossFeeB)
    {
        if (_wLower != _wUpper) {
            (uint128 fA, uint128 fB) = pendingFees(pool, owner, _wLower, _wUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }
        if (_bLower != _bUpper) {
            (uint128 fA, uint128 fB) = pendingFees(pool, owner, _bLower, _bUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }
        if (_lLower != _lUpper) {
            (uint128 fA, uint128 fB) = pendingFees(pool, owner, _lLower, _lUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  INTERNAL PURE — Range Building & Math
    // ═══════════════════════════════════════════════════════════════

    /// @notice Computes wide, base, bid, and ask tick boundaries centered on the current tick
    function buildRanges(int24 currentTick, int24 tickSpacing, int24 wideRange, int24 baseRange, int24 limitRange, int24 maxTick)
        internal
        pure
        returns (RangeResult memory r)
    {
        // Center on nearest aligned tick for symmetric price ranges.
        // This ensures tickLower + tickUpper ≈ 2*currentTick, giving
        // sqrtPriceLower * sqrtPriceUpper ≈ sqrtPriceCurrent² (equal value split).
        int24 center = _alignNearest(currentTick, tickSpacing);

        r.wL = _clamp(center - wideRange, maxTick);
        r.wU = _clamp(center + wideRange, maxTick);

        r.bL = _clamp(center - baseRange, maxTick);
        r.bU = _clamp(center + baseRange, maxTick);

        // Limit ranges must be strictly single-sided (no overlap with current price).
        // Use floor/ceil to guarantee bid is entirely below and ask entirely above.
        int24 floor = _alignDown(currentTick, tickSpacing);
        int24 ceil = floor + tickSpacing;

        r.bidL = _clamp(floor - limitRange, maxTick);
        r.bidU = floor;

        r.askL = ceil;
        r.askU = _clamp(ceil + limitRange, maxTick);
    }

    /// @notice Returns the maximum mintable liquidity given available tokenA and tokenB
    function maxLiquidityFromTokens(int24 lower, int24 upper, uint256 availA, uint256 availB, uint160 sqrtPriceX96) internal pure returns (uint128) {
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(lower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(upper);

        if (sqrtPriceX96 <= sqrtA) {
            return _liquidityForAmount0(sqrtA, sqrtB, availA);
        } else if (sqrtPriceX96 >= sqrtB) {
            return _liquidityForAmount1(sqrtA, sqrtB, availB);
        } else {
            uint128 liq0 = _liquidityForAmount0(sqrtPriceX96, sqrtB, availA);
            uint128 liq1 = _liquidityForAmount1(sqrtA, sqrtPriceX96, availB);
            return liq0 < liq1 ? liq0 : liq1;
        }
    }

    /// @notice Computes exact tokenB needed for a given tokenA, weighted across base and wide ranges
    /// @dev Uses discrete Uniswap V3 liquidity math (matching _deployAll) to eliminate rounding dust.
    function stableForVolatile(uint256 amountA, uint160 sqrtPriceX96, int24 center, int24 baseHalfWidth, int24 wideHalfWidth, uint256 wideWeightBps)
        external
        pure
        returns (uint256)
    {
        uint256 baseWeight = 10_000 - wideWeightBps;
        uint256 baseA = FullMath.mulDiv(amountA, baseWeight, 10_000);
        uint256 wideA = amountA - baseA;

        return _ratioB(baseA, sqrtPriceX96, center - baseHalfWidth, center + baseHalfWidth)
            + _ratioB(wideA, sqrtPriceX96, center - wideHalfWidth, center + wideHalfWidth);
    }

    /// @notice Converts a tokenA amount to its equivalent tokenB value using the sqrt price
    function toValueB(uint256 amountA, uint160 sqrtPriceX96) external pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amountA, uint256(sqrtPriceX96), Q96), uint256(sqrtPriceX96), Q96);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRIVATE — Rebalancer Helpers
    // ═══════════════════════════════════════════════════════════════

    /// @notice Checks cooldown, minimum tick movement, and TWAP deviation before rebalance
    function _validatePreconditions(ALMState storage s) private view {
        if (s.lastRebalanceAt > 0) {
            uint32 cooldown = s.config.rebalanceCooldownSeconds();
            if (block.timestamp < uint256(s.lastRebalanceAt) + cooldown) revert CooldownActive();
        }
        (, int24 tick,,,,,) = s.uniPool.slot0();
        int24 minMove = s.config.minTickMovement();
        int24 delta = tick - s.anchorTick;
        if (delta < 0) delta = -delta;
        if (delta < minMove) revert InsufficientTickMove();
        _checkTwapDeviation(s);
    }

    /// @notice Returns token amounts in a single Uniswap range position
    function _rangeTokens(ALMState storage s, int24 lower, int24 upper) private view returns (uint256 amountA, uint256 amountB) {
        if (lower == upper) return (0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        if (liquidity == 0) return (0, 0);
        (amountA, amountB) = positionTokens(s.uniPool, lower, upper, liquidity, false);
    }

    /// @notice Returns available token balances after subtracting reserved fee amounts
    function _idleBalances(ALMState storage s) private view returns (uint256 idleA, uint256 idleB) {
        uint256 balA = s.tokenA.balanceOf(address(this));
        uint256 balB = s.tokenB.balanceOf(address(this));
        uint256 reservedA = uint256(s.treasuryOwedA) + uint256(s.cdpOwedA);
        uint256 reservedB = uint256(s.treasuryOwedB) + uint256(s.cdpOwedB);
        unchecked {
            idleA = balA > reservedA ? balA - reservedA : 0;
            idleB = balB > reservedB ? balB - reservedB : 0;
        }
    }

    /// @notice Burns proportional liquidity from one range and collects tokens plus fees
    function _withdrawRange(ALMState storage s, int24 lower, int24 upper, uint256 burnAmount, uint256 supply)
        private
        returns (uint256 posA, uint256 posB, uint256 feesA, uint256 feesB)
    {
        if (lower == upper) return (0, 0, 0, 0);

        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        if (liquidity == 0) return (0, 0, 0, 0);

        uint128 burnLiq = uint128(FullMath.mulDiv(uint256(liquidity), burnAmount, supply));
        if (burnLiq == 0) return (0, 0, 0, 0);

        (posA, posB) = s.uniPool.burn(lower, upper, burnLiq);

        {
            (uint256 collected0, uint256 collected1) = s.uniPool.collect(address(this), lower, upper, type(uint128).max, type(uint128).max);
            unchecked {
                feesA = collected0 > posA ? collected0 - posA : 0;
                feesB = collected1 > posB ? collected1 - posB : 0;
            }
        }
    }

    /// @notice Burns all liquidity from wide, base, and limit ranges and collects everything
    function _drainAll(ALMState storage s) private returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        (uint256 cA, uint256 cB, uint256 fA, uint256 fB) = _drainRange(s, s.wLower, s.wUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;

        (cA, cB, fA, fB) = _drainRange(s, s.bLower, s.bUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;

        (cA, cB, fA, fB) = _drainRange(s, s.lLower, s.lUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;
    }

    /// @notice Burns all liquidity from a single range and separates principal from fees
    function _drainRange(ALMState storage s, int24 lower, int24 upper) private returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        if (lower == upper) return (0, 0, 0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        uint256 burned0;
        uint256 burned1;
        if (liquidity > 0) (burned0, burned1) = s.uniPool.burn(lower, upper, liquidity);
        (collectedA, collectedB) = s.uniPool.collect(address(this), lower, upper, type(uint128).max, type(uint128).max);
        unchecked {
            feesA = collectedA > burned0 ? collectedA - burned0 : 0;
            feesB = collectedB > burned1 ? collectedB - burned1 : 0;
        }
    }

    /// @notice Accrues CDP and protocol fee shares from collected trading fees
    function _splitFees(ALMState storage s, uint256 feesA, uint256 feesB) private {
        if (feesA == 0 && feesB == 0) return;
        uint16 cdpBps = s.config.cdpFeeShareBps();
        uint16 protocolBps = s.config.protocolFeeShareBps();
        s.cdpOwedA += uint128(FullMath.mulDiv(feesA, cdpBps, 10_000));
        s.cdpOwedB += uint128(FullMath.mulDiv(feesB, cdpBps, 10_000));
        s.treasuryOwedA += uint128(FullMath.mulDiv(feesA, protocolBps, 10_000));
        s.treasuryOwedB += uint128(FullMath.mulDiv(feesB, protocolBps, 10_000));
    }

    /// @notice Builds new range boundaries from config and writes them to state with updated anchor
    function _buildAndSetRanges(ALMState storage s, int24 tick) private {
        int24 maxTick = s.maxUsableTick;
        int24 _anchorTick = s.anchorTick;
        int24 tickSpacing;
        int24 wideRange;
        int24 baseRange;
        int24 limitRange;
        {
            IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
            tickSpacing = p.tickSpacing;
            wideRange = p.wideRangeTicks;
            baseRange = p.baseRangeTicks;
            limitRange = p.limitRangeTicks;
        }

        RangeResult memory r = buildRanges(tick, tickSpacing, wideRange, baseRange, limitRange, maxTick);

        s.wLower = r.wL;
        s.wUpper = r.wU;
        s.bLower = r.bL;
        s.bUpper = r.bU;
        bool above = tick >= _anchorTick;
        s.lLower = above ? r.askL : r.bidL;
        s.lUpper = above ? r.askU : r.bidU;
        s.anchorTick = tick;
        s.lastRebalanceAt = uint48(block.timestamp);
    }

    /// @notice Distributes idle tokens across base, wide, and limit ranges as Uniswap liquidity
    function _deployAll(ALMState storage s) private {
        if (s.wLower == s.wUpper && s.bLower == s.bUpper && s.lLower == s.lUpper) return;

        (uint160 sqrtPriceX96,,,,,,) = s.uniPool.slot0();
        (uint256 availA, uint256 availB) = _idleBalances(s);
        if (availA == 0 && availB == 0) return;

        uint256[4] memory budget; // [baseA, baseB, wideA, wideB]
        {
            uint256 baseWt = 10_000 - s.config.getPool(s.poolId).wideWeightBps;
            budget[0] = FullMath.mulDiv(availA, baseWt, 10_000); // baseA
            budget[2] = availA - budget[0]; // wideA

            // Compute exact USDC each range needs from its WETH budget.
            budget[1] = _ratioB(budget[0], sqrtPriceX96, s.bLower, s.bUpper); // baseB
            budget[3] = _ratioB(budget[2], sqrtPriceX96, s.wLower, s.wUpper); // wideB

            // If total exceeds available, scale down proportionally
            uint256 totalNeededB = budget[1] + budget[3];
            if (totalNeededB > availB && totalNeededB > 0) {
                budget[1] = FullMath.mulDiv(availB, budget[1], totalNeededB);
                budget[3] = availB - budget[1];
            }
            // Remaining availB beyond budget goes to limit range via remB
        }

        uint256 remA = availA;
        uint256 remB = availB;

        if (s.bLower != s.bUpper) {
            (uint256 uA, uint256 uB) = _mintRange(s, s.bLower, s.bUpper, budget[0], budget[1], sqrtPriceX96);
            remA -= uA;
            remB -= uB;
        }
        if (s.wLower != s.wUpper && (remA > 0 || remB > 0)) {
            uint256 wA = budget[2] > remA ? remA : budget[2];
            uint256 wB = budget[3] > remB ? remB : budget[3];
            (uint256 uA, uint256 uB) = _mintRange(s, s.wLower, s.wUpper, wA, wB, sqrtPriceX96);
            remA -= uA;
            remB -= uB;
        }
        if (s.lLower != s.lUpper && (remA > 0 || remB > 0)) {
            (uint256 uA, uint256 uB) = _mintRange(s, s.lLower, s.lUpper, remA, remB, sqrtPriceX96);
            remA -= uA;
            remB -= uB;
        }
    }

    /// @dev Compute exact tokenB that Uniswap will consume for a given tokenA budget.
    ///      Mirrors _mintRange: compute liq from amountA, then derive amountB from that liq.
    ///      Rounds DOWN so each range gets at most what it can consume, ensuring USDC
    ///      is the bottleneck and excess WETH flows to the limit range (above tick).
    function _ratioB(uint256 amountA, uint160 sqrtPriceX96, int24 lower, int24 upper) private pure returns (uint256) {
        if (lower == upper || amountA == 0) return 0;
        uint160 sqrtL = TickMath.getSqrtRatioAtTick(lower);
        uint160 sqrtU = TickMath.getSqrtRatioAtTick(upper);

        if (sqrtPriceX96 <= sqrtL) return 0;
        if (sqrtPriceX96 >= sqrtU) return type(uint256).max;

        uint128 liq = _liquidityForAmount0(sqrtPriceX96, sqrtU, amountA);
        if (liq == 0) return 0;

        return _getAmount1(sqrtL, sqrtPriceX96, liq, false);
    }

    /// @notice Mints maximum liquidity into a single range from available token budgets
    function _mintRange(ALMState storage s, int24 lower, int24 upper, uint256 availA, uint256 availB, uint160 sqrtPriceX96)
        private
        returns (uint256 usedA, uint256 usedB)
    {
        uint128 liq = maxLiquidityFromTokens(lower, upper, availA, availB, sqrtPriceX96);
        if (liq == 0) return (0, 0);

        (usedA, usedB) = s.uniPool.mint(address(this), lower, upper, liq, "");
    }

    /// @notice Executes a token swap via an external router with slippage protection
    function _executeSwap(ALMState storage s, SwapInstruction calldata ix) private {
        uint256 buyBalBefore;
        uint256 sellBalBefore;
        if (ix.sellA) {
            sellBalBefore = s.tokenA.balanceOf(address(this));
            buyBalBefore = s.tokenB.balanceOf(address(this));
            s.tokenA.forceApprove(ix.router, ix.sellAmount);
        } else {
            sellBalBefore = s.tokenB.balanceOf(address(this));
            buyBalBefore = s.tokenA.balanceOf(address(this));
            s.tokenB.forceApprove(ix.router, ix.sellAmount);
        }

        (bool success,) = ix.router.call(ix.routerPayload);
        if (!success) revert SwapFailed();

        if (ix.sellA) {
            s.tokenA.forceApprove(ix.router, 0);
        } else {
            s.tokenB.forceApprove(ix.router, 0);
        }

        // Validate: sell side must not lose more than sellAmount
        uint256 sold;
        uint256 received;
        if (ix.sellA) {
            sold = sellBalBefore - s.tokenA.balanceOf(address(this));
            received = s.tokenB.balanceOf(address(this)) - buyBalBefore;
        } else {
            sold = sellBalBefore - s.tokenB.balanceOf(address(this));
            received = s.tokenA.balanceOf(address(this)) - buyBalBefore;
        }
        if (sold > ix.sellAmount) revert SwapFailed();
        if (received < ix.minReceived) revert SlippageSwap();
    }

    /// @notice Reverts if spot price deviates too far from the TWAP
    function _checkTwapDeviation(ALMState storage s) private view {
        uint32 twapWindow = s.config.twapWindowSeconds();
        if (twapWindow == 0) return;

        (, int24 spotTick,,,,,) = s.uniPool.slot0();

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapWindow;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = s.uniPool.observe(secondsAgos);

        int56 twapDelta = tickCumulatives[1] - tickCumulatives[0];
        int24 twap = int24(twapDelta / int56(uint56(twapWindow)));
        if (twapDelta < 0 && (twapDelta % int56(uint56(twapWindow)) != 0)) twap--;

        int24 deviation = spotTick - twap;
        if (deviation < 0) deviation = -deviation;

        int24 maxDeviation = s.config.maxTwapDeviationTicks();
        if (deviation > maxDeviation) revert TwapDeviation();
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRIVATE — Tick & Range Math
    // ═══════════════════════════════════════════════════════════════

    /// @notice Rounds a tick down to the nearest tick spacing boundary
    function _alignDown(int24 tick, int24 spacing) private pure returns (int24) {
        if (tick >= 0) {
            return (tick / spacing) * spacing;
        } else {
            return ((tick - spacing + 1) / spacing) * spacing;
        }
    }

    /// @notice Rounds a tick to the nearest tick spacing boundary (floor or ceil)
    function _alignNearest(int24 tick, int24 spacing) private pure returns (int24) {
        int24 floor = _alignDown(tick, spacing);
        int24 ceil = floor + spacing;
        return (tick - floor <= ceil - tick) ? floor : ceil;
    }

    /// @notice Clamps a tick to the [-maxTick, maxTick] range
    function _clamp(int24 tick, int24 maxTick) private pure returns (int24) {
        if (tick < -maxTick) return -maxTick;
        if (tick > maxTick) return maxTick;
        return tick;
    }

    /// @notice Calculates cumulative fee growth inside a tick range from global and outside values
    function _feeGrowthInside(IUniswapV3Pool pool, int24 lower, int24 upper) private view returns (uint256 fg0, uint256 fg1) {
        (, int24 currentTick,,,,,) = pool.slot0();

        uint256 feeGrowthGlobal0 = pool.feeGrowthGlobal0X128();
        uint256 feeGrowthGlobal1 = pool.feeGrowthGlobal1X128();

        (,, uint256 feeGrowthOutside0Lower, uint256 feeGrowthOutside1Lower,,,,) = pool.ticks(lower);
        (,, uint256 feeGrowthOutside0Upper, uint256 feeGrowthOutside1Upper,,,,) = pool.ticks(upper);

        uint256 feeGrowthBelow0;
        uint256 feeGrowthBelow1;
        uint256 feeGrowthAbove0;
        uint256 feeGrowthAbove1;

        unchecked {
            if (currentTick >= lower) {
                feeGrowthBelow0 = feeGrowthOutside0Lower;
                feeGrowthBelow1 = feeGrowthOutside1Lower;
            } else {
                feeGrowthBelow0 = feeGrowthGlobal0 - feeGrowthOutside0Lower;
                feeGrowthBelow1 = feeGrowthGlobal1 - feeGrowthOutside1Lower;
            }

            if (currentTick < upper) {
                feeGrowthAbove0 = feeGrowthOutside0Upper;
                feeGrowthAbove1 = feeGrowthOutside1Upper;
            } else {
                feeGrowthAbove0 = feeGrowthGlobal0 - feeGrowthOutside0Upper;
                feeGrowthAbove1 = feeGrowthGlobal1 - feeGrowthOutside1Upper;
            }

            fg0 = feeGrowthGlobal0 - feeGrowthBelow0 - feeGrowthAbove0;
            fg1 = feeGrowthGlobal1 - feeGrowthBelow1 - feeGrowthAbove1;
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRIVATE — Uniswap V3 Token Math
    // ═══════════════════════════════════════════════════════════════

    /// @notice Computes token0 amount for a given liquidity and sqrt price range
    function _getAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity, bool roundUp) private pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 numerator = uint256(liquidity) << 96;
        uint256 diff = uint256(sqrtUpper) - uint256(sqrtLower);

        if (roundUp) {
            return FullMath.mulDivRoundingUp(numerator, diff, uint256(sqrtUpper)) / uint256(sqrtLower) + 1;
        } else {
            return FullMath.mulDiv(numerator, diff, uint256(sqrtUpper)) / uint256(sqrtLower);
        }
    }

    /// @notice Computes token1 amount for a given liquidity and sqrt price range
    function _getAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity, bool roundUp) private pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 diff = uint256(sqrtUpper) - uint256(sqrtLower);

        if (roundUp) {
            return FullMath.mulDivRoundingUp(uint256(liquidity), diff, Q96);
        } else {
            return FullMath.mulDiv(uint256(liquidity), diff, Q96);
        }
    }

    /// @notice Derives liquidity from a token0 amount and sqrt price bounds
    function _liquidityForAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount0) private pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 intermediate = FullMath.mulDiv(uint256(sqrtLower), uint256(sqrtUpper), Q96);
        return uint128(FullMath.mulDiv(amount0, intermediate, uint256(sqrtUpper) - uint256(sqrtLower)));
    }

    /// @notice Derives liquidity from a token1 amount and sqrt price bounds
    function _liquidityForAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount1) private pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        return uint128(FullMath.mulDiv(amount1, Q96, uint256(sqrtUpper) - uint256(sqrtLower)));
    }
}
