// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";

/// @title UniV3Math — Uniswap V3 position math helpers
library UniV3Math {
    uint256 constant Q96 = 2 ** 96;
    uint256 constant Q128 = 2 ** 128;

    /// @notice Calculate token amounts for a position given liquidity and tick range
    function positionAmounts(uint160 sqrtPriceX96, int24 currentTick, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(tickUpper);

        if (currentTick < tickLower) {
            amount0 = _getAmount0(sqrtA, sqrtB, liquidity);
        } else if (currentTick >= tickUpper) {
            amount1 = _getAmount1(sqrtA, sqrtB, liquidity);
        } else {
            amount0 = _getAmount0(sqrtPriceX96, sqrtB, liquidity);
            amount1 = _getAmount1(sqrtA, sqrtPriceX96, liquidity);
        }
    }

    /// @notice Calculate max liquidity that can be minted from available tokens
    function maxLiquidityFromAmounts(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint256 amount0, uint256 amount1)
        internal
        pure
        returns (uint128 liquidity)
    {
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(tickUpper);

        if (sqrtPriceX96 <= sqrtA) {
            liquidity = _liquidityForAmount0(sqrtA, sqrtB, amount0);
        } else if (sqrtPriceX96 >= sqrtB) {
            liquidity = _liquidityForAmount1(sqrtA, sqrtB, amount1);
        } else {
            uint128 liq0 = _liquidityForAmount0(sqrtPriceX96, sqrtB, amount0);
            uint128 liq1 = _liquidityForAmount1(sqrtA, sqrtPriceX96, amount1);
            liquidity = liq0 < liq1 ? liq0 : liq1;
        }
    }

    /// @notice Get sqrtPriceX96 at a given tick
    function getSqrtRatioAtTick(int24 tick) internal pure returns (uint160) {
        return TickMath.getSqrtRatioAtTick(tick);
    }

    /// @notice Calculate unclaimed fees for a position
    function pendingFees(IUniswapV3Pool pool, address owner, int24 tickLower, int24 tickUpper) internal view returns (uint128 fee0, uint128 fee1) {
        bytes32 key = keccak256(abi.encodePacked(owner, tickLower, tickUpper));
        (uint128 liquidity, uint256 feeGrowthInside0Last, uint256 feeGrowthInside1Last, uint128 tokensOwed0, uint128 tokensOwed1) = pool.positions(key);

        (uint256 feeGrowthInside0, uint256 feeGrowthInside1) = _feeGrowthInside(pool, tickLower, tickUpper);

        unchecked {
            fee0 = tokensOwed0 + uint128(FullMath.mulDiv(feeGrowthInside0 - feeGrowthInside0Last, liquidity, Q128));
            fee1 = tokensOwed1 + uint128(FullMath.mulDiv(feeGrowthInside1 - feeGrowthInside1Last, liquidity, Q128));
        }
    }

    // ──────────────────── Internal helpers ────────────────────

    /// @notice Calculates token0 amount from liquidity and sqrt price range
    function _getAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity) private pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);
        uint256 numerator = uint256(liquidity) << 96;
        uint256 diff = uint256(sqrtUpper) - uint256(sqrtLower);
        return FullMath.mulDiv(numerator, diff, uint256(sqrtUpper)) / uint256(sqrtLower);
    }

    /// @notice Calculates token1 amount from liquidity and sqrt price range
    function _getAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint128 liquidity) private pure returns (uint256) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);
        return FullMath.mulDiv(uint256(liquidity), uint256(sqrtUpper) - uint256(sqrtLower), Q96);
    }

    /// @notice Derives liquidity from a token0 amount and sqrt price range
    function _liquidityForAmount0(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount0) private pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);
        uint256 intermediate = FullMath.mulDiv(uint256(sqrtLower), uint256(sqrtUpper), Q96);
        return uint128(FullMath.mulDiv(amount0, intermediate, uint256(sqrtUpper) - uint256(sqrtLower)));
    }

    /// @notice Derives liquidity from a token1 amount and sqrt price range
    function _liquidityForAmount1(uint160 sqrtLower, uint160 sqrtUpper, uint256 amount1) private pure returns (uint128) {
        if (sqrtLower > sqrtUpper) (sqrtLower, sqrtUpper) = (sqrtUpper, sqrtLower);
        return uint128(FullMath.mulDiv(amount1, Q96, uint256(sqrtUpper) - uint256(sqrtLower)));
    }

    /// @notice Computes fee growth inside a tick range from global and outside values
    function _feeGrowthInside(IUniswapV3Pool pool, int24 lower, int24 upper) private view returns (uint256 fg0, uint256 fg1) {
        (, int24 currentTick,,,,,) = pool.slot0();
        uint256 feeGrowthGlobal0 = pool.feeGrowthGlobal0X128();
        uint256 feeGrowthGlobal1 = pool.feeGrowthGlobal1X128();
        (,, uint256 fgOut0Lower, uint256 fgOut1Lower,,,,) = pool.ticks(lower);
        (,, uint256 fgOut0Upper, uint256 fgOut1Upper,,,,) = pool.ticks(upper);

        unchecked {
            uint256 fgBelow0 = currentTick >= lower ? fgOut0Lower : feeGrowthGlobal0 - fgOut0Lower;
            uint256 fgBelow1 = currentTick >= lower ? fgOut1Lower : feeGrowthGlobal1 - fgOut1Lower;
            uint256 fgAbove0 = currentTick < upper ? fgOut0Upper : feeGrowthGlobal0 - fgOut0Upper;
            uint256 fgAbove1 = currentTick < upper ? fgOut1Upper : feeGrowthGlobal1 - fgOut1Upper;
            fg0 = feeGrowthGlobal0 - fgBelow0 - fgAbove0;
            fg1 = feeGrowthGlobal1 - fgBelow1 - fgAbove1;
        }
    }
}
