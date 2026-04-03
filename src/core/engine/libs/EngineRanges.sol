// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";

library EngineRanges {
    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant Q128 = 1 << 128;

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

    // ──────────────────── Tick helpers ────────────────────

    function _alignDown(int24 tick, int24 spacing) internal pure returns (int24) {
        if (tick >= 0) {
            return (tick / spacing) * spacing;
        } else {
            return ((tick - spacing + 1) / spacing) * spacing;
        }
    }

    function _clamp(int24 tick, int24 maxTick) internal pure returns (int24) {
        if (tick < -maxTick) return -maxTick;
        if (tick > maxTick) return maxTick;
        return tick;
    }

    // ──────────────────── Range building ────────────────────

    function buildRanges(int24 currentTick, int24 tickSpacing, int24 wideRange, int24 baseRange, int24 limitRange, int24 maxTick)
        external
        pure
        returns (RangeResult memory r)
    {
        int24 floor = _alignDown(currentTick, tickSpacing);
        int24 ceil = floor + tickSpacing;

        r.wL = _clamp(floor - wideRange, maxTick);
        r.wU = _clamp(ceil + wideRange, maxTick);

        r.bL = _clamp(floor - baseRange, maxTick);
        r.bU = _clamp(ceil + baseRange, maxTick);

        r.bidL = _clamp(floor - limitRange, maxTick);
        r.bidU = floor;

        r.askL = ceil;
        r.askU = _clamp(ceil + limitRange, maxTick);
    }

    // ──────────────────── Position token amounts ────────────────────

    function positionTokens(IUniswapV3Pool pool, int24 lower, int24 upper, uint128 liquidity, bool roundUp)
        external
        view
        returns (uint256 amountA, uint256 amountB)
    {
        (uint160 sqrtPriceX96, int24 tick,,,,,) = pool.slot0();

        uint160 sqrtA = TickMath.getSqrtRatioAtTick(lower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(upper);

        if (tick < lower) {
            // Current price below range — entire position is token0
            amountA = _getAmount0(sqrtA, sqrtB, liquidity, roundUp);
        } else if (tick >= upper) {
            // Current price above range — entire position is token1
            amountB = _getAmount1(sqrtA, sqrtB, liquidity, roundUp);
        } else {
            // Current price inside range — split between both tokens
            amountA = _getAmount0(sqrtPriceX96, sqrtB, liquidity, roundUp);
            amountB = _getAmount1(sqrtA, sqrtPriceX96, liquidity, roundUp);
        }
    }

    // ──────────────────── Max liquidity from token amounts ────────────────────

    function maxLiquidityFromTokens(int24 lower, int24 upper, uint256 availA, uint256 availB, uint160 sqrtPriceX96) external pure returns (uint128) {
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

    // ──────────────────── Pending fees ────────────────────

    function pendingFees(IUniswapV3Pool pool, address owner, int24 lower, int24 upper) external view returns (uint128 feeA, uint128 feeB) {
        bytes32 key = keccak256(abi.encodePacked(owner, lower, upper));

        (uint128 liquidity, uint256 feeGrowthInside0Last, uint256 feeGrowthInside1Last, uint128 tokensOwed0, uint128 tokensOwed1) = pool.positions(key);

        (uint256 feeGrowthInside0, uint256 feeGrowthInside1) = _feeGrowthInside(pool, lower, upper);

        // Unchecked: fee growth values are designed to underflow safely
        unchecked {
            feeA = tokensOwed0 + uint128(FullMath.mulDiv(feeGrowthInside0 - feeGrowthInside0Last, liquidity, Q128));
            feeB = tokensOwed1 + uint128(FullMath.mulDiv(feeGrowthInside1 - feeGrowthInside1Last, liquidity, Q128));
        }
    }

    // ──────────────────── Internal: fee growth inside ────────────────────

    function _feeGrowthInside(IUniswapV3Pool pool, int24 lower, int24 upper) internal view returns (uint256 fg0, uint256 fg1) {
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

    // ──────────────────── Internal: Uniswap V3 token math ────────────────────

    function _getAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity, bool roundUp) internal pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 numerator = uint256(liquidity) << 96;
        uint256 diff = uint256(sqrtUpper) - uint256(sqrtLower);

        if (roundUp) {
            return FullMath.mulDivRoundingUp(numerator, diff, uint256(sqrtUpper)) / uint256(sqrtLower) + 1;
        } else {
            return FullMath.mulDiv(numerator, diff, uint256(sqrtUpper)) / uint256(sqrtLower);
        }
    }

    function _getAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity, bool roundUp) internal pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 diff = uint256(sqrtUpper) - uint256(sqrtLower);

        if (roundUp) {
            return FullMath.mulDivRoundingUp(uint256(liquidity), diff, Q96);
        } else {
            return FullMath.mulDiv(uint256(liquidity), diff, Q96);
        }
    }

    function _liquidityForAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount0) internal pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        uint256 intermediate = FullMath.mulDiv(uint256(sqrtLower), uint256(sqrtUpper), Q96);
        return uint128(FullMath.mulDiv(amount0, intermediate, uint256(sqrtUpper) - uint256(sqrtLower)));
    }

    function _liquidityForAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount1) internal pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);

        return uint128(FullMath.mulDiv(amount1, Q96, uint256(sqrtUpper) - uint256(sqrtLower)));
    }
}
