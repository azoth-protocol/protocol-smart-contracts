// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AzothTestBase } from "../AzothTestBase.sol";
import { AzothALMLib } from "../../src/core/engine/libs/AzothALMLib.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { IAzothConfig } from "../../src/interfaces/IAzothConfig.sol";

// ─── Harness: exposes library functions for testing ────────────────────

contract EngineRangesHarness {
    function buildRanges(int24 currentTick, int24 tickSpacing, int24 wideRange, int24 baseRange, int24 limitRange, int24 maxTick)
        external
        pure
        returns (AzothALMLib.RangeResult memory)
    {
        return AzothALMLib.buildRanges(currentTick, tickSpacing, wideRange, baseRange, limitRange, maxTick);
    }

    function positionTokens(IUniswapV3Pool pool, int24 lower, int24 upper, uint128 liquidity, bool roundUp)
        external
        view
        returns (uint256 amountA, uint256 amountB)
    {
        return AzothALMLib.positionTokens(pool, lower, upper, liquidity, roundUp);
    }

    function maxLiquidityFromTokens(int24 lower, int24 upper, uint256 availA, uint256 availB, uint160 sqrtPriceX96) external pure returns (uint128) {
        return AzothALMLib.maxLiquidityFromTokens(lower, upper, availA, availB, sqrtPriceX96);
    }

    function pendingFees(IUniswapV3Pool pool, address owner, int24 lower, int24 upper) external view returns (uint128 feeA, uint128 feeB) {
        return AzothALMLib.pendingFees(pool, owner, lower, upper);
    }
}

// ─── Helper library: exposes internal _alignDown and _clamp ────────────

library EngineRangesTestHelper {
    function alignDown(int24 tick, int24 spacing) internal pure returns (int24) {
        if (tick >= 0) {
            return (tick / spacing) * spacing;
        } else {
            return ((tick - spacing + 1) / spacing) * spacing;
        }
    }

    function alignNearest(int24 tick, int24 spacing) internal pure returns (int24) {
        int24 floor = alignDown(tick, spacing);
        int24 ceil = floor + spacing;
        return (tick - floor <= ceil - tick) ? floor : ceil;
    }

    function clamp(int24 tick, int24 maxTick) internal pure returns (int24) {
        if (tick < -maxTick) return -maxTick;
        if (tick > maxTick) return maxTick;
        return tick;
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────

contract EngineRangesTest is AzothTestBase {
    using EngineRangesTestHelper for int24;

    EngineRangesHarness harness;
    IUniswapV3Pool pool;

    int24 constant TICK_SPACING = 10; // 500-fee pool

    function setUp() public override {
        super.setUp();
        harness = new EngineRangesHarness();
        pool = IUniswapV3Pool(UNI_POOL);
    }

    // ═══════════════════════════════════════════════════════════════
    //  TICK ALIGNMENT (_alignDown tested via helper copy)
    // ═══════════════════════════════════════════════════════════════

    function test_alignDown_positiveTick() public pure {
        int24 result = EngineRangesTestHelper.alignDown(196215, 10);
        assertEq(result, 196210);
    }

    function test_alignDown_negativeTick() public pure {
        int24 result = EngineRangesTestHelper.alignDown(-196215, 10);
        assertEq(result, -196220);
    }

    function test_alignDown_exactMultiple() public pure {
        int24 result = EngineRangesTestHelper.alignDown(196210, 10);
        assertEq(result, 196210);
    }

    function test_alignDown_zeroTick() public pure {
        int24 result = EngineRangesTestHelper.alignDown(0, 10);
        assertEq(result, 0);
    }

    function test_alignDown_negativeExactMultiple() public pure {
        int24 result = EngineRangesTestHelper.alignDown(-196210, 10);
        assertEq(result, -196210);
    }

    // ═══════════════════════════════════════════════════════════════
    //  TICK CLAMPING (_clamp tested via helper copy)
    // ═══════════════════════════════════════════════════════════════

    function test_clamp_withinBounds() public pure {
        int24 result = EngineRangesTestHelper.clamp(100, 887272);
        assertEq(result, 100);
    }

    function test_clamp_exceedsPositiveMax() public pure {
        int24 result = EngineRangesTestHelper.clamp(900000, 887272);
        assertEq(result, 887272);
    }

    function test_clamp_exceedsNegativeMax() public pure {
        int24 result = EngineRangesTestHelper.clamp(-900000, 887272);
        assertEq(result, -887272);
    }

    function test_clamp_exactlyAtBoundary() public pure {
        int24 result = EngineRangesTestHelper.clamp(887272, 887272);
        assertEq(result, 887272);
    }

    function test_clamp_exactlyAtNegativeBoundary() public pure {
        int24 result = EngineRangesTestHelper.clamp(-887272, 887272);
        assertEq(result, -887272);
    }

    // ═══════════════════════════════════════════════════════════════
    //  RANGE BUILDING (buildRanges)
    // ═══════════════════════════════════════════════════════════════

    function test_buildRanges_correctWideBoundaries() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        int24 center = EngineRangesTestHelper.alignNearest(currentTick, TICK_SPACING);

        assertEq(r.wL, center - WIDE_RANGE_TICKS);
        assertEq(r.wU, center + WIDE_RANGE_TICKS);
    }

    function test_buildRanges_correctBaseBoundaries() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        int24 center = EngineRangesTestHelper.alignNearest(currentTick, TICK_SPACING);

        assertEq(r.bL, center - BASE_RANGE_TICKS);
        assertEq(r.bU, center + BASE_RANGE_TICKS);
    }

    function test_buildRanges_correctLimitBid() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        // bid: [floor - limitRange, floor] — strictly below current price
        assertEq(r.bidL, floor - LIMIT_RANGE_TICKS);
        assertEq(r.bidU, floor);
    }

    function test_buildRanges_correctLimitAsk() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);
        int24 ceil = floor + TICK_SPACING;

        // ask: [ceil, ceil + limitRange] — strictly above current price
        assertEq(r.askL, ceil);
        assertEq(r.askU, ceil + LIMIT_RANGE_TICKS);
    }

    function test_buildRanges_wideClampedAtMaxTick() public view {
        // Use a very small maxTick to force clamping
        int24 smallMax = 1000;
        AzothALMLib.RangeResult memory r = harness.buildRanges(0, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, smallMax);

        // wide range of 5310 should be clamped to +/-1000
        assertEq(r.wU, smallMax);
        assertEq(r.wL, -smallMax);
    }

    function test_buildRanges_wideClampedAtMinTick() public view {
        // Extreme negative tick: wide range extends beyond -maxTick
        int24 smallMax = 2000;
        int24 negativeTick = -1990;
        AzothALMLib.RangeResult memory r = harness.buildRanges(negativeTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, smallMax);

        // floor(-1990, 10) = -1990. floor - 5310 = -7300 > clamped to -2000
        assertEq(r.wL, -smallMax);
    }

    function test_buildRanges_atZeroTick() public view {
        AzothALMLib.RangeResult memory r = harness.buildRanges(0, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        // center = alignNearest(0, 10) = 0, floor = 0, ceil = 10
        assertEq(r.wL, 0 - WIDE_RANGE_TICKS);
        assertEq(r.wU, 0 + WIDE_RANGE_TICKS);
        assertEq(r.bL, 0 - BASE_RANGE_TICKS);
        assertEq(r.bU, 0 + BASE_RANGE_TICKS);
        assertEq(r.bidL, 0 - LIMIT_RANGE_TICKS);
        assertEq(r.bidU, int24(0));
        assertEq(r.askL, TICK_SPACING);
        assertEq(r.askU, TICK_SPACING + LIMIT_RANGE_TICKS);
    }

    function test_buildRanges_allRangesTickAligned() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        // All boundaries should be divisible by tick spacing
        assertEq(r.wL % TICK_SPACING, 0);
        assertEq(r.wU % TICK_SPACING, 0);
        assertEq(r.bL % TICK_SPACING, 0);
        assertEq(r.bU % TICK_SPACING, 0);
        assertEq(r.bidL % TICK_SPACING, 0);
        assertEq(r.bidU % TICK_SPACING, 0);
        assertEq(r.askL % TICK_SPACING, 0);
        assertEq(r.askU % TICK_SPACING, 0);
    }

    function test_buildRanges_wideContainsBase() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        AzothALMLib.RangeResult memory r =
            harness.buildRanges(currentTick, TICK_SPACING, WIDE_RANGE_TICKS, BASE_RANGE_TICKS, LIMIT_RANGE_TICKS, TickMath.MAX_TICK);

        assertTrue(r.wL <= r.bL);
        assertTrue(r.wU >= r.bU);
    }

    // ═══════════════════════════════════════════════════════════════
    //  POSITION TOKEN AMOUNTS (using real pool)
    // ═══════════════════════════════════════════════════════════════

    function test_positionTokens_priceInRange() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor - 1000;
        int24 upper = floor + 1000 + TICK_SPACING;
        uint128 liquidity = 1e18;

        (uint256 amountA, uint256 amountB) = harness.positionTokens(pool, lower, upper, liquidity, false);

        // Both amounts should be > 0 since price is within range
        assertTrue(amountA > 0, "amountA should be > 0");
        assertTrue(amountB > 0, "amountB should be > 0");
    }

    function test_positionTokens_zeroLiquidity() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor - 1000;
        int24 upper = floor + 1000 + TICK_SPACING;

        (uint256 amountA, uint256 amountB) = harness.positionTokens(pool, lower, upper, 0, false);

        assertEq(amountA, 0, "amountA should be 0");
        assertEq(amountB, 0, "amountB should be 0");
    }

    function test_positionTokens_roundUpVsDown() public view {
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor - 1000;
        int24 upper = floor + 1000 + TICK_SPACING;
        uint128 liquidity = 1e18;

        (uint256 amountADown, uint256 amountBDown) = harness.positionTokens(pool, lower, upper, liquidity, false);
        (uint256 amountAUp, uint256 amountBUp) = harness.positionTokens(pool, lower, upper, liquidity, true);

        // Round-up should be >= round-down
        assertTrue(amountAUp >= amountADown, "roundUp amountA >= roundDown");
        assertTrue(amountBUp >= amountBDown, "roundUp amountB >= roundDown");
    }

    function test_positionTokens_belowRange() public view {
        // Use a range entirely above the current tick
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor + 5000;
        int24 upper = floor + 10000;
        uint128 liquidity = 1e18;

        (uint256 amountA, uint256 amountB) = harness.positionTokens(pool, lower, upper, liquidity, false);

        // Price below range: entire position is token0
        assertTrue(amountA > 0, "amountA should be > 0 when price below range");
        assertEq(amountB, 0, "amountB should be 0 when price below range");
    }

    function test_positionTokens_aboveRange() public view {
        // Use a range entirely below the current tick
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor - 10000;
        int24 upper = floor - 5000;
        uint128 liquidity = 1e18;

        (uint256 amountA, uint256 amountB) = harness.positionTokens(pool, lower, upper, liquidity, false);

        // Price above range: entire position is token1
        assertEq(amountA, 0, "amountA should be 0 when price above range");
        assertTrue(amountB > 0, "amountB should be > 0 when price above range");
    }

    // ═══════════════════════════════════════════════════════════════
    //  LIQUIDITY FROM TOKENS (maxLiquidityFromTokens)
    // ═══════════════════════════════════════════════════════════════

    function test_maxLiquidity_balanced() public view {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        int24 lower = -202000;
        int24 upper = -198000;

        uint256 availA = 1 ether;
        uint256 availB = 2000e6;

        uint128 liq = harness.maxLiquidityFromTokens(lower, upper, availA, availB, sqrtPriceX96);
        assertTrue(liq > 0, "liquidity should be > 0");
    }

    function test_maxLiquidity_zeroTokens() public view {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        int24 lower = -202000;
        int24 upper = -198000;

        uint128 liq = harness.maxLiquidityFromTokens(lower, upper, 0, 0, sqrtPriceX96);
        assertEq(liq, 0, "liquidity should be 0 with zero tokens");
    }

    function test_maxLiquidity_onlyToken0() public view {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        // Range entirely above current price -> only token0 needed
        int24 lower = -195000;
        int24 upper = -190000;

        uint128 liq = harness.maxLiquidityFromTokens(lower, upper, 1 ether, 0, sqrtPriceX96);
        assertTrue(liq > 0, "liquidity should be > 0 with only token0");
    }

    function test_maxLiquidity_onlyToken1() public view {
        (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
        // Range entirely below current price -> only token1 needed
        int24 lower = -210000;
        int24 upper = -205000;

        uint128 liq = harness.maxLiquidityFromTokens(lower, upper, 0, 2000e6, sqrtPriceX96);
        assertTrue(liq > 0, "liquidity should be > 0 with only token1");
    }

    function test_maxLiquidity_symmetricRange() public view {
        (uint160 sqrtPriceX96, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        int24 lower = floor - 2000;
        int24 upper = floor + 2000 + TICK_SPACING;

        uint128 liq1 = harness.maxLiquidityFromTokens(lower, upper, 1 ether, 2000e6, sqrtPriceX96);
        uint128 liq2 = harness.maxLiquidityFromTokens(lower, upper, 10 ether, 20000e6, sqrtPriceX96);

        // More tokens -> more liquidity
        assertTrue(liq2 > liq1, "more tokens should give more liquidity");
    }

    // ═══════════════════════════════════════════════════════════════
    //  PENDING FEES (using real pool)
    // ═══════════════════════════════════════════════════════════════

    function test_pendingFees_noTrading() public view {
        // Random address with no position -> fees should be 0
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 floor = EngineRangesTestHelper.alignDown(currentTick, TICK_SPACING);

        (uint128 feeA, uint128 feeB) = harness.pendingFees(pool, address(0xdead), floor - 1000, floor + 1000);

        assertEq(feeA, 0, "feeA should be 0 with no position");
        assertEq(feeB, 0, "feeB should be 0 with no position");
    }

    function test_pendingFees_almPositionAfterSwaps() public {
        // First do a rebalance so ALM has positions, then generate fees
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 10 ether);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        // Generate trading fees via swaps
        _generateFees(50_000e6);

        // Read the pool entry to get the ALM ranges
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        (, int24 currentTick,,,,,) = pool.slot0();
        int24 center = EngineRangesTestHelper.alignNearest(currentTick, p.tickSpacing);

        // Check wide range fees (ALM is the position owner)
        int24 wideLower = center - p.wideRangeTicks;
        int24 wideUpper = center + p.wideRangeTicks;

        (uint128 feeA, uint128 feeB) = harness.pendingFees(pool, address(alm), wideLower, wideUpper);

        // After swaps, at least one fee token should be > 0
        assertTrue(feeA > 0 || feeB > 0, "should have fees after swaps");
    }
}
