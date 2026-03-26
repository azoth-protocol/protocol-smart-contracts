// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v3-periphery/contracts/libraries/LiquidityAmounts.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";

/// @title TransmuterLib
/// @notice Pure and view math helpers for Transmuter — share/amount calculations,
///         liquidity math, tick utilities, and TWAP reads. All stateful pool
///         interactions remain in Transmuter; this library handles only computation.
library TransmuterLib {
    uint24 internal constant MINIMUM_LIQUIDITY = 1e3;

    // ═══════════════════════════════════════════════════════════
    //                   SHARE MATH
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute shares to mint and exact token amounts to pull for a deposit.
    ///         Mirrors Uniswap V2 pro-rata logic extended for two-token pools.
    /// @param _totalSupply   Current ALM LP token supply before this deposit.
    /// @param total0         Total token0 managed by the ALM (idle + in-range).
    /// @param total1         Total token1 managed by the ALM.
    /// @param amount0Desired Maximum token0 the depositor is willing to provide.
    /// @param amount1Desired Maximum token1 the depositor is willing to provide.
    /// @return shares  LP shares to mint.
    /// @return amount0 Actual token0 to pull (≤ amount0Desired).
    /// @return amount1 Actual token1 to pull (≤ amount1Desired).
    function calcSharesAndAmounts(uint256 _totalSupply, uint256 total0, uint256 total1, uint256 amount0Desired, uint256 amount1Desired)
        internal
        pure
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (_totalSupply == 0) {
            // First deposit: accept full desired amounts; lock MINIMUM_LIQUIDITY to dead address.
            amount0 = amount0Desired;
            amount1 = amount1Desired;
            shares = (amount0 > amount1 ? amount0 : amount1) - MINIMUM_LIQUIDITY;
        } else if (total0 == 0) {
            // Pool is token1-only; scale by token1.
            amount1 = amount1Desired;
            shares = (amount1 * _totalSupply) / total1;
        } else if (total1 == 0) {
            // Pool is token0-only; scale by token0.
            amount0 = amount0Desired;
            shares = (amount0 * _totalSupply) / total0;
        } else {
            // Normal case: use whichever token constrains the ratio first.
            uint256 cross0 = amount0Desired * total1;
            uint256 cross1 = amount1Desired * total0;
            uint256 cross = cross0 > cross1 ? cross1 : cross0;
            if (cross == 0) revert AzothErrors.ZeroCross();
            amount0 = (cross - 1) / total1 + 1; // ceil division
            amount1 = (cross - 1) / total0 + 1;
            shares = (cross * _totalSupply) / total0 / total1;
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                  LIQUIDITY MATH
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute the maximum liquidity achievable from (amount0, amount1) in a tick range.
    /// @param tickLower    Lower tick of the position.
    /// @param tickUpper    Upper tick of the position.
    /// @param amount0      Available token0.
    /// @param amount1      Available token1.
    /// @param sqrtRatioX96 Current pool sqrt price (Q64.96).
    /// @return liquidity   Maximum mintable liquidity units.
    function liquidityForAmounts(int24 tickLower, int24 tickUpper, uint256 amount0, uint256 amount1, uint160 sqrtRatioX96)
        internal
        pure
        returns (uint128 liquidity)
    {
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtRatioX96, TickMath.getSqrtRatioAtTick(tickLower), TickMath.getSqrtRatioAtTick(tickUpper), amount0, amount1
        );
    }

    /// @notice Compute token amounts backing a liquidity position given a current sqrt price.
    /// @param sqrtRatioX96 Current pool sqrt price (Q64.96).
    /// @param tickLower    Lower tick of the position.
    /// @param tickUpper    Upper tick of the position.
    /// @param liquidity    Liquidity units of the position.
    /// @param roundUp      Whether to round amounts up (use true for burn-preview safety).
    /// @return amount0     Token0 amount.
    /// @return amount1     Token1 amount.
    function amountsForLiquidity(uint160 sqrtRatioX96, int24 tickLower, int24 tickUpper, uint128 liquidity, bool roundUp)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(tickUpper);
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);

        if (sqrtRatioX96 <= sqrtA) {
            amount0 = getAmount0(sqrtA, sqrtB, liquidity, roundUp);
        } else if (sqrtRatioX96 < sqrtB) {
            amount0 = getAmount0(sqrtRatioX96, sqrtB, liquidity, roundUp);
            amount1 = getAmount1(sqrtA, sqrtRatioX96, liquidity, roundUp);
        } else {
            amount1 = getAmount1(sqrtA, sqrtB, liquidity, roundUp);
        }
    }

    /// @notice Token0 amount for liquidity between two sqrt prices.
    /// @dev    Implements Uniswap V3 formula: L·(√B − √A) / (√A·√B).
    /// @param sqrtA    Lower sqrt price (Q64.96).
    /// @param sqrtB    Upper sqrt price (Q64.96).
    /// @param liq      Liquidity units.
    /// @param roundUp  Round the result up.
    /// @return         Token0 amount.
    function getAmount0(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) internal pure returns (uint256) {
        if (roundUp) {
            return Math.mulDiv(uint256(liq) << 96, sqrtB - sqrtA, sqrtB, Math.Rounding.Ceil) / sqrtA + 1;
        }
        return Math.mulDiv(uint256(liq) << 96, sqrtB - sqrtA, sqrtB) / sqrtA;
    }

    /// @notice Token1 amount for liquidity between two sqrt prices.
    /// @dev    Implements Uniswap V3 formula: L·(√B − √A) / 2^96.
    /// @param sqrtA    Lower sqrt price (Q64.96).
    /// @param sqrtB    Upper sqrt price (Q64.96).
    /// @param liq      Liquidity units.
    /// @param roundUp  Round the result up.
    /// @return         Token1 amount.
    function getAmount1(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) internal pure returns (uint256) {
        if (roundUp) {
            return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96, Math.Rounding.Ceil);
        }
        return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96);
    }

    // ═══════════════════════════════════════════════════════════
    //                    TICK UTILITIES
    // ═══════════════════════════════════════════════════════════

    /// @notice Round a tick down to the nearest multiple of tickSpacing.
    /// @param tick         Raw tick value (can be negative).
    /// @param tickSpacing  Pool tick spacing.
    /// @return             Floored tick aligned to tickSpacing.
    function floorTick(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        int24 compressed = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) compressed--;
        return compressed * tickSpacing;
    }

    /// @notice Clamp a tick to [−maxTick, +maxTick] so it never exceeds pool bounds.
    /// @param tick    Tick to clamp.
    /// @param maxTick Maximum absolute tick (must be a multiple of tickSpacing).
    /// @return        Clamped tick.
    function boundTick(int24 tick, int24 maxTick) internal pure returns (int24) {
        if (tick < -maxTick) return -maxTick;
        if (tick > maxTick) return maxTick;
        return tick;
    }

    // ═══════════════════════════════════════════════════════════
    //                       TWAP
    // ═══════════════════════════════════════════════════════════

    /// @notice Read the time-weighted average tick from the Uniswap V3 pool over `twapDuration` seconds.
    /// @param pool         The Uniswap V3 pool to query.
    /// @param twapDuration Lookback window in seconds (e.g. 600 = 10 min).
    /// @return twapTick    Average tick over the window.
    function getTwap(IUniswapV3Pool pool, uint32 twapDuration) internal view returns (int24 twapTick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapDuration;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);
        twapTick = int24((tickCumulatives[1] - tickCumulatives[0]) / int56(int32(twapDuration)));
    }
}
