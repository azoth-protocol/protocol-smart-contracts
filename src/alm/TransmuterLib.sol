// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";
import { LiquidityAmounts } from "@uniswap/v3-periphery/contracts/libraries/LiquidityAmounts.sol";
import { PositionKey } from "@uniswap/v3-periphery/contracts/libraries/PositionKey.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";

/// @title TransmuterLib
/// @notice Pure and view math helpers for Transmuter — share/amount calculations,
///         liquidity math, tick utilities, and TWAP reads. All stateful pool
///         interactions remain in Transmuter; this library handles only computation.
library TransmuterLib {
    uint24 internal constant MINIMUM_LIQUIDITY = 1e3;
    uint24 internal constant HUNDRED_PERCENT = 1e6;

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
        external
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
            // Use mulDiv to avoid precision loss from sequential division
            shares = FullMath.mulDiv(cross, _totalSupply, uint256(total0) * uint256(total1));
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
        external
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
        external
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        return _amountsForLiquidity(sqrtRatioX96, tickLower, tickUpper, liquidity, roundUp);
    }

    function _amountsForLiquidity(uint160 sqrtRatioX96, int24 tickLower, int24 tickUpper, uint128 liquidity, bool roundUp)
        private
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
    function getAmount0(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) private pure returns (uint256) {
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
    function getAmount1(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) private pure returns (uint256) {
        if (roundUp) {
            return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96, Math.Rounding.Ceil);
        }
        return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96);
    }

    // ═══════════════════════════════════════════════════════════
    //                    TICK UTILITIES
    // ═══════════════════════════════════════════════════════════

    /// @notice Round a tick down to the nearest multiple of tickSpacing.
    function floorTick(int24 tick, int24 tickSpacing) external pure returns (int24) {
        return _floorTick(tick, tickSpacing);
    }

    function _floorTick(int24 tick, int24 tickSpacing) private pure returns (int24) {
        int24 compressed = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) compressed--;
        return compressed * tickSpacing;
    }

    /// @notice Clamp a tick to [−maxTick, +maxTick] so it never exceeds pool bounds.
    function boundTick(int24 tick, int24 maxTick) external pure returns (int24) {
        return _boundTick(tick, maxTick);
    }

    function _boundTick(int24 tick, int24 maxTick) private pure returns (int24) {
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
    function getTwap(IUniswapV3Pool pool, uint32 twapDuration) private view returns (int24 twapTick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapDuration;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);
        twapTick = int24((tickCumulatives[1] - tickCumulatives[0]) / int56(int32(twapDuration)));
    }

    // ═══════════════════════════════════════════════════════════
    //                UNCLAIMED FEE CALCULATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute unclaimed fees for a single Uniswap V3 position (pure view, no state changes).
    /// @dev    Replicates the Uniswap V3 fee accounting: reads feeGrowthGlobal and per-tick
    ///         feeGrowthOutside to derive the current feeGrowthInside, then computes the
    ///         delta against the position's stored feeGrowthInsideLast. Adds tokensOwed
    ///         (fees already settled but not yet collected).
    /// @param pool              The Uniswap V3 pool.
    /// @param tickLower         Lower tick of the position.
    /// @param tickUpper         Upper tick of the position.
    /// @param liquidity         Position liquidity.
    /// @param feeGrowthInside0Last  Position's stored feeGrowthInside0LastX128.
    /// @param feeGrowthInside1Last  Position's stored feeGrowthInside1LastX128.
    /// @param tokensOwed0       Settled but uncollected token0 fees.
    /// @param tokensOwed1       Settled but uncollected token1 fees.
    /// @return fee0  Total unclaimed token0 fees (pending + owed).
    /// @return fee1  Total unclaimed token1 fees (pending + owed).
    function computeUnclaimedFees(
        IUniswapV3Pool pool,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 feeGrowthInside0Last,
        uint256 feeGrowthInside1Last,
        uint128 tokensOwed0,
        uint128 tokensOwed1
    ) private view returns (uint256 fee0, uint256 fee1) {
        (, int24 tick,,,,,) = pool.slot0();

        fee0 = _computeFeesEarned(pool, true, feeGrowthInside0Last, tick, tickLower, tickUpper, liquidity) + uint256(tokensOwed0);
        fee1 = _computeFeesEarned(pool, false, feeGrowthInside1Last, tick, tickLower, tickUpper, liquidity) + uint256(tokensOwed1);
    }

    /// @dev Compute pending fees for one token using the Uniswap V3 feeGrowth accounting.
    ///      All arithmetic is in unchecked blocks because feeGrowth values are designed
    ///      to underflow safely (they use modular 256-bit arithmetic).
    function _computeFeesEarned(IUniswapV3Pool pool, bool isZero, uint256 feeGrowthInsideLast, int24 tick, int24 tickLower, int24 tickUpper, uint128 liquidity)
        private
        view
        returns (uint256 fee)
    {
        uint256 feeGrowthOutsideLower;
        uint256 feeGrowthOutsideUpper;
        uint256 feeGrowthGlobal;

        if (isZero) {
            feeGrowthGlobal = pool.feeGrowthGlobal0X128();
            (,, feeGrowthOutsideLower,,,,,) = pool.ticks(tickLower);
            (,, feeGrowthOutsideUpper,,,,,) = pool.ticks(tickUpper);
        } else {
            feeGrowthGlobal = pool.feeGrowthGlobal1X128();
            (,,, feeGrowthOutsideLower,,,,) = pool.ticks(tickLower);
            (,,, feeGrowthOutsideUpper,,,,) = pool.ticks(tickUpper);
        }

        // All feeGrowth math uses unchecked modular arithmetic (per Uniswap V3 spec)
        unchecked {
            uint256 feeGrowthBelow;
            if (tick >= tickLower) {
                feeGrowthBelow = feeGrowthOutsideLower;
            } else {
                feeGrowthBelow = feeGrowthGlobal - feeGrowthOutsideLower;
            }

            uint256 feeGrowthAbove;
            if (tick < tickUpper) {
                feeGrowthAbove = feeGrowthOutsideUpper;
            } else {
                feeGrowthAbove = feeGrowthGlobal - feeGrowthOutsideUpper;
            }

            uint256 feeGrowthInside = feeGrowthGlobal - feeGrowthBelow - feeGrowthAbove;

            fee = FullMath.mulDiv(liquidity, feeGrowthInside - feeGrowthInsideLast, 0x100000000000000000000000000000000);
        }
    }

    // ═══════════════════════════════════════════════════════════
    //              EXTERNAL HELPERS (called via DELEGATECALL)
    // ═══════════════════════════════════════════════════════════

    /// @notice Revert if spot tick deviates from TWAP by more than maxTwapDeviation.
    function checkTwap(IUniswapV3Pool pool, uint32 twapDuration, int24 maxTwapDeviation) external view {
        (, int24 tick,,,,,) = pool.slot0();
        int24 twapTick = getTwap(pool, twapDuration);
        int24 deviation = tick > twapTick ? tick - twapTick : twapTick - tick;
        if (deviation > maxTwapDeviation) revert AzothErrors.TwapDeviation();
    }

    /// @notice Total token0 and token1 managed by the ALM (idle + in-range + discounted fees).
    /// @param pool         The Uniswap V3 pool.
    /// @param self         The ALM contract address (for balances and position keys).
    /// @param token0       Pool token0.
    /// @param token1       Pool token1.
    /// @param positions    Three position tick ranges: [wide, base, limit].
    /// @param cdpFeeShare  Fraction of fees forwarded to CDP (out of 1e6).
    function computeTotalAmounts(IUniswapV3Pool pool, address self, IERC20 token0, IERC20 token1, int24[2][3] memory positions, uint24 cdpFeeShare)
        external
        view
        returns (uint256 total0, uint256 total1)
    {
        total0 = token0.balanceOf(self);
        total1 = token1.balanceOf(self);

        (uint160 sqrtRatioX96,,,,,,) = pool.slot0();

        for (uint256 i; i < 3; i++) {
            (uint256 pos0, uint256 pos1) = _positionValue(pool, self, sqrtRatioX96, positions[i][0], positions[i][1], cdpFeeShare);
            total0 += pos0;
            total1 += pos1;
        }
    }

    /// @dev Compute principal + discounted fees for a single position.
    function _positionValue(IUniswapV3Pool pool, address self, uint160 sqrtRatioX96, int24 tickLower, int24 tickUpper, uint24 cdpFeeShare)
        private
        view
        returns (uint256 amt0, uint256 amt1)
    {
        bytes32 key = PositionKey.compute(self, tickLower, tickUpper);
        (uint128 liq, uint256 fg0, uint256 fg1, uint128 owed0, uint128 owed1) = pool.positions(key);
        if (liq == 0) return (0, 0);

        (amt0, amt1) = _amountsForLiquidity(sqrtRatioX96, tickLower, tickUpper, liq, false);

        (uint256 fee0, uint256 fee1) = computeUnclaimedFees(pool, tickLower, tickUpper, liq, fg0, fg1, owed0, owed1);
        amt0 += fee0 - (fee0 * cdpFeeShare) / HUNDRED_PERCENT;
        amt1 += fee1 - (fee1 * cdpFeeShare) / HUNDRED_PERCENT;
    }

    /// @notice Compute wide + base position bounds from the current tick and thresholds.
    function computePositionBounds(
        int24 tick,
        int24 tickSpacing,
        int24 maxTick,
        int24 wideLowerThreshold,
        int24 wideUpperThreshold,
        int24 baseLowerThreshold,
        int24 baseUpperThreshold
    ) external pure returns (int24 wideLower, int24 wideUpper, int24 baseLower, int24 baseUpper, int24 tickFloor, int24 tickCeil) {
        tickFloor = _floorTick(tick, tickSpacing);
        tickCeil = tickFloor + tickSpacing;

        wideLower = _boundTick(tickFloor - wideLowerThreshold, maxTick);
        wideUpper = _boundTick(tickCeil + wideUpperThreshold, maxTick);
        baseLower = _boundTick(tickFloor - baseLowerThreshold, maxTick);
        baseUpper = _boundTick(tickCeil + baseUpperThreshold, maxTick);
    }

    /// @notice Decide whether the limit order is a bid or ask and compute its liquidity.
    function decideLimitOrder(
        int24 tickFloor,
        int24 tickCeil,
        int24 limitLowerThreshold,
        int24 limitUpperThreshold,
        uint256 balance0,
        uint256 balance1,
        uint160 sqrtRatioX96
    ) external pure returns (int24 limitLower, int24 limitUpper, uint128 limitLiq) {
        int24 bidLower = tickFloor - limitLowerThreshold;
        int24 bidUpper = tickFloor;
        int24 askLower = tickCeil;
        int24 askUpper = tickCeil + limitUpperThreshold;

        uint128 bidLiq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtRatioX96, TickMath.getSqrtRatioAtTick(bidLower), TickMath.getSqrtRatioAtTick(bidUpper), balance0, balance1
        );
        uint128 askLiq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtRatioX96, TickMath.getSqrtRatioAtTick(askLower), TickMath.getSqrtRatioAtTick(askUpper), balance0, balance1
        );

        if (bidLiq > askLiq) {
            return (bidLower, bidUpper, bidLiq);
        } else {
            return (askLower, askUpper, askLiq);
        }
    }
}
