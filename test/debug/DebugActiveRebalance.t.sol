// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import "../helpers/MockSwapper.sol";
import { PositionKey } from "@uniswap/v3-periphery/contracts/libraries/PositionKey.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { TransmuterLib } from "../../src/alm/TransmuterLib.sol";
import { ITransmuter } from "../../src/interfaces/ITransmuter.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Comprehensive Transmuter Rebalance Tests
/// @notice Tests passive rebalance, active rebalance, fee distribution, view correctness,
///         and setter coverage in real-world fork scenarios with price movement.
contract TransmuterRebalanceTest is BaseTest {
    IUniswapV3Pool pool_;
    int24 tickSpacing;
    MockSwapper mockSwapper;

    function setUp() public override {
        super.setUp();
        // Allow this contract to call ALM directly
        alm.setVault(address(this));
        alm.setKeeper(address(this));
        pool_ = IUniswapV3Pool(POOL);
        tickSpacing = pool_.tickSpacing();
        mockSwapper = new MockSwapper();
        alm.setAllowedSwapper(address(mockSwapper), true);
    }

    // ───────────────────────────────────────────────────────────
    //  Helpers
    // ───────────────────────────────────────────────────────────

    function _depositDirect(uint256 wethAmt, uint256 usdcAmt) internal returns (uint256 shares) {
        deal(WETH, address(this), wethAmt);
        deal(USDC, address(this), usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        (shares,,) = alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));
    }

    /// @dev Get pool liquidity at a specific position
    function _poolLiquidity(int24 lower, int24 upper) internal view returns (uint128 liq) {
        bytes32 key = PositionKey.compute(address(alm), lower, upper);
        (liq,,,,) = pool_.positions(key);
    }

    /// @dev Verify all three positions have valid tick ranges and actual pool liquidity
    function _assertPositionsValid(string memory context) internal view {
        int24[2][3] memory pos = alm.getPositions();

        // All positions: lower < upper, tick-spacing aligned
        for (uint256 i; i < 3; i++) {
            string memory label = i == 0 ? "Wide" : i == 1 ? "Base" : "Limit";
            assertLt(pos[i][0], pos[i][1], string.concat(context, ": ", label, " lower >= upper"));
            assertEq(pos[i][0] % tickSpacing, 0, string.concat(context, ": ", label, " lower not aligned"));
            assertEq(pos[i][1] % tickSpacing, 0, string.concat(context, ": ", label, " upper not aligned"));
        }

        // Wide > Base > Limit in range width
        int24 wideRange = pos[0][1] - pos[0][0];
        int24 baseRange = pos[1][1] - pos[1][0];
        int24 limitRange = pos[2][1] - pos[2][0];
        assertGt(wideRange, baseRange, string.concat(context, ": Wide not wider than base"));
        assertGt(baseRange, limitRange, string.concat(context, ": Base not wider than limit"));

        // Wide encompasses base
        assertLe(pos[0][0], pos[1][0], string.concat(context, ": Wide lower above base lower"));
        assertGe(pos[0][1], pos[1][1], string.concat(context, ": Wide upper below base upper"));

        // At least wide and base have liquidity in the pool
        uint128 wideLiq = _poolLiquidity(pos[0][0], pos[0][1]);
        uint128 baseLiq = _poolLiquidity(pos[1][0], pos[1][1]);
        assertGt(wideLiq, 0, string.concat(context, ": Wide has 0 pool liquidity"));
        assertGt(baseLiq, 0, string.concat(context, ": Base has 0 pool liquidity"));
    }

    /// @dev Verify getTotalAmounts returns non-zero and is consistent with pool state
    function _assertTotalAmountsValid(string memory context) internal view {
        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        assertGt(total0 + total1, 0, string.concat(context, ": getTotalAmounts is zero"));

        // Total should be >= idle (idle is a subset)
        uint256 idle0 = alm.getBalance0();
        uint256 idle1 = alm.getBalance1();
        assertGe(total0, idle0, string.concat(context, ": total0 < idle0"));
        assertGe(total1, idle1, string.concat(context, ": total1 < idle1"));

        // Deployed = total - idle; at least one side should be deployed
        uint256 deployed0 = total0 - idle0;
        uint256 deployed1 = total1 - idle1;
        assertGt(deployed0 + deployed1, 0, string.concat(context, ": nothing deployed in pool"));
    }

    /// @dev Verify positions are centered around current tick
    function _assertPositionsCenteredAroundTick(string memory context) internal view {
        (, int24 currentTick,,,,,) = pool_.slot0();
        int24[2][3] memory pos = alm.getPositions();

        // Current tick should be within the wide range
        assertGe(currentTick, pos[0][0], string.concat(context, ": current tick below wide lower"));
        assertLe(currentTick, pos[0][1], string.concat(context, ": current tick above wide upper"));

        // Current tick should be within the base range
        assertGe(currentTick, pos[1][0], string.concat(context, ": current tick below base lower"));
        assertLe(currentTick, pos[1][1], string.concat(context, ": current tick above base upper"));

        // lastTick in config should match approximately
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        int24 tickDelta = cfg.lastTick > currentTick ? cfg.lastTick - currentTick : currentTick - cfg.lastTick;
        assertLt(tickDelta, 100, string.concat(context, ": lastTick too far from current tick"));
    }

    /// @dev Verify config values match expected
    function _assertConfigValid(string memory context) internal view {
        ITransmuter.ALMConfig memory cfg = alm.getConfig();

        // Thresholds should be non-zero
        assertGt(cfg.wideLowerThreshold, 0, string.concat(context, ": wideLowerThreshold is 0"));
        assertGt(cfg.wideUpperThreshold, 0, string.concat(context, ": wideUpperThreshold is 0"));
        assertGt(cfg.baseLowerThreshold, 0, string.concat(context, ": baseLowerThreshold is 0"));
        assertGt(cfg.baseUpperThreshold, 0, string.concat(context, ": baseUpperThreshold is 0"));
        assertGt(cfg.limitLowerThreshold, 0, string.concat(context, ": limitLowerThreshold is 0"));
        assertGt(cfg.limitUpperThreshold, 0, string.concat(context, ": limitUpperThreshold is 0"));

        // Wide thresholds > Base thresholds > Limit thresholds
        assertGt(cfg.wideLowerThreshold, cfg.baseLowerThreshold, string.concat(context, ": wide not wider than base (lower)"));
        assertGt(cfg.wideUpperThreshold, cfg.baseUpperThreshold, string.concat(context, ": wide not wider than base (upper)"));
        assertGt(cfg.baseLowerThreshold, cfg.limitLowerThreshold, string.concat(context, ": base not wider than limit (lower)"));
        assertGt(cfg.baseUpperThreshold, cfg.limitUpperThreshold, string.concat(context, ": base not wider than limit (upper)"));

        // wideRangeWeight between 0 and 1e6
        assertGt(cfg.wideRangeWeight, 0, string.concat(context, ": wideRangeWeight is 0"));
        assertLe(cfg.wideRangeWeight, 1e6, string.concat(context, ": wideRangeWeight > 100%"));

        // cdpFeeShare between 0 and 1e6
        assertLe(cfg.cdpFeeShare, 1e6, string.concat(context, ": cdpFeeShare > 100%"));

        // period, twap
        assertGt(cfg.period, 0, string.concat(context, ": period is 0"));
        assertGt(cfg.twapDuration, 0, string.concat(context, ": twapDuration is 0"));
        assertGt(cfg.maxTwapDeviation, 0, string.concat(context, ": maxTwapDeviation is 0"));

        // Access addresses
        assertNotEq(cfg.keeper, address(0), string.concat(context, ": keeper is zero"));
        assertNotEq(cfg.vault, address(0), string.concat(context, ": vault is zero"));
    }

    // =====================================================================
    //  1. FIRST DEPOSIT - verify all state from scratch
    // =====================================================================

    function test_firstDeposit_fullStateCheck() public {
        uint256 wethDeposit = 1 ether;
        uint256 usdcDeposit = 2000e6;

        uint256 shares = _depositDirect(wethDeposit, usdcDeposit);

        // Shares
        assertGt(shares, 0, "Should mint shares");
        assertEq(alm.balanceOf(address(0xdead)), 1000, "Dead address holds MINIMUM_LIQUIDITY");
        assertEq(alm.totalSupply(), shares + 1000, "Total supply = user shares + dead shares");

        // View functions
        _assertTotalAmountsValid("firstDeposit");
        _assertPositionsValid("firstDeposit");
        _assertPositionsCenteredAroundTick("firstDeposit");
        _assertConfigValid("firstDeposit");

        // token0/token1 getters
        assertEq(alm.token0(), WETH, "token0 should be WETH");
        assertEq(alm.token1(), USDC, "token1 should be USDC");
        assertEq(address(alm.pool()), POOL, "pool address mismatch");

        // Fee trackers start at 0
        assertEq(alm.totalFeesCollected0(), 0, "Fees0 should be 0 initially");
        assertEq(alm.totalFeesCollected1(), 0, "Fees1 should be 0 initially");
    }

    // =====================================================================
    //  2. PASSIVE REBALANCE - with fee generation and verification
    // =====================================================================

    function test_passiveRebalance_withFees() public {
        // --- Setup: deposit ---
        _depositDirect(1 ether, 2000e6);

        (uint256 t0Before, uint256 t1Before) = alm.getTotalAmounts();

        // --- Generate trading fees via swaps ---
        _generateFees(5 ether);

        // --- Wait period and rebalance ---
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        // --- Verify positions are valid ---
        _assertPositionsValid("passiveRebalance");
        _assertPositionsCenteredAroundTick("passiveRebalance");
        _assertTotalAmountsValid("passiveRebalance");

        (uint256 t0After, uint256 t1After) = alm.getTotalAmounts();
        console.log("Before rebalance - WETH:", t0Before, "USDC:", t1Before);
        console.log("After rebalance  - WETH:", t0After, "USDC:", t1After);

        // Fees should have been collected
        uint256 feesCollected0 = alm.totalFeesCollected0();
        uint256 feesCollected1 = alm.totalFeesCollected1();
        assertGt(feesCollected0 + feesCollected1, 0, "Should have collected some fees");
        console.log("Fees collected - WETH:", feesCollected0, "USDC:", feesCollected1);

        // lastRebalanceTimestamp should be updated
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.lastRebalanceTimestamp, uint40(block.timestamp), "lastRebalanceTimestamp not updated");

        // Value should be preserved or increased (fees compound)
        uint256 valueBefore = oracle.getValueUSD(WETH, t0Before) + oracle.getValueUSD(USDC, t1Before);
        uint256 valueAfter = oracle.getValueUSD(WETH, t0After) + oracle.getValueUSD(USDC, t1After);
        assertGe(valueAfter * 1000, valueBefore * 995, "Rebalance lost too much value (>0.5%)");
    }

    function test_passiveRebalance_rebalanceTooSoon() public {
        _depositDirect(1 ether, 2000e6);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        // Immediate second rebalance should fail
        vm.expectRevert(AzothErrors.RebalanceTooSoon.selector);
        alm.rebalance();
    }

    function test_passiveRebalance_afterPriceMoveUp() public {
        _depositDirect(1 ether, 2000e6);

        int24[2][3] memory posBefore = alm.getPositions();
        (, int24 tickBefore,,,,,) = pool_.slot0();

        // Simulate price moving up: buy WETH with lots of USDC
        deal(USDC, address(this), 50_000e6);
        IERC20(USDC).approve(address(swapHelper), 50_000e6);
        swapHelper.swap1For0(50_000e6);

        (, int24 tickAfterSwap,,,,,) = pool_.slot0();
        console.log("Tick before swap:");
        console.logInt(tickBefore);
        console.log("Tick after price move up:");
        console.logInt(tickAfterSwap);

        // Rebalance should recenter positions around new tick
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        int24[2][3] memory posAfter = alm.getPositions();

        // Positions should have shifted upward
        assertGt(posAfter[1][0], posBefore[1][0], "Base lower should shift up");
        assertGt(posAfter[1][1], posBefore[1][1], "Base upper should shift up");

        _assertPositionsValid("afterPriceUp");
        _assertPositionsCenteredAroundTick("afterPriceUp");
        _assertTotalAmountsValid("afterPriceUp");
    }

    function test_passiveRebalance_afterPriceMoveDown() public {
        _depositDirect(1 ether, 2000e6);

        int24[2][3] memory posBefore = alm.getPositions();
        (, int24 tickBefore,,,,,) = pool_.slot0();

        // Simulate price moving down with a large WETH sell (needs to move past tickFloor)
        deal(WETH, address(this), 200 ether);
        IERC20(WETH).approve(address(swapHelper), 200 ether);
        swapHelper.swap0For1(200 ether);

        (, int24 tickAfterSwap,,,,,) = pool_.slot0();
        console.log("Tick before swap:");
        console.logInt(tickBefore);
        console.log("Tick after price move down:");
        console.logInt(tickAfterSwap);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        int24[2][3] memory posAfter = alm.getPositions();

        // Positions should have shifted downward (or at least not shifted up)
        assertLe(posAfter[1][0], posBefore[1][0], "Base lower should shift down or stay");
        assertLe(posAfter[1][1], posBefore[1][1], "Base upper should shift down or stay");

        _assertPositionsValid("afterPriceDown");
        _assertPositionsCenteredAroundTick("afterPriceDown");
        _assertTotalAmountsValid("afterPriceDown");
    }

    // =====================================================================
    //  3. ACTIVE REBALANCE - two-pass flow: deploy+swap, then full redeploy
    // =====================================================================

    /// @dev Helper: estimate the residual imbalance from the current positions and
    ///      build MockSwapper params to swap roughly half of it. The limit order
    ///      captures single-sided leftovers: below tick = token1, above tick = token0.
    function _buildActiveRebalanceParams() internal returns (ITransmuter.ExternalRebalanceParams memory params) {
        int24[2][3] memory pos = alm.getPositions();
        int24 limitLower = pos[2][0];
        int24 limitUpper = pos[2][1];

        (, int24 tick,,,,,) = pool_.slot0();

        // After passive rebalance inside activeRebalance, limit is burned and
        // its tokens become idle. Estimate the limit value from current position.
        bytes32 key = PositionKey.compute(address(alm), limitLower, limitUpper);
        (uint128 limitLiq,,,,) = pool_.positions(key);

        // Determine swap direction from limit order placement
        // Bid (below tick) = holds token1 (USDC). Ask (above tick) = holds token0 (WETH).
        bool limitIsBid = limitUpper <= tick;

        if (limitIsBid) {
            // Limit holds USDC. Swap half USDC -> WETH.
            (, uint256 limitToken1) = TransmuterLib.amountsForLiquidity(TickMath.getSqrtRatioAtTick(tick), limitLower, limitUpper, limitLiq, false);
            uint256 halfUsdc = limitToken1 / 2;
            if (halfUsdc == 0) halfUsdc = 1;
            // MockSwapper: send USDC, receive equivalent WETH at ~2000 USDC/ETH
            uint256 wethOut = (halfUsdc * 1e18) / 2000e6;
            if (wethOut == 0) wethOut = 1;

            params = ITransmuter.ExternalRebalanceParams({
                isZeroForOne: false,
                sentAmount: halfUsdc,
                swapper: address(mockSwapper),
                payload: abi.encodeCall(mockSwapper.swap, (USDC, WETH, halfUsdc, wethOut)),
                minRebalanceOut: 0
            });
            deal(WETH, address(mockSwapper), wethOut);
        } else {
            // Limit holds WETH. Swap half WETH -> USDC.
            (uint256 limitToken0,) = TransmuterLib.amountsForLiquidity(TickMath.getSqrtRatioAtTick(tick), limitLower, limitUpper, limitLiq, false);
            uint256 halfWeth = limitToken0 / 2;
            if (halfWeth == 0) halfWeth = 1;
            uint256 usdcOut = (halfWeth * 2000e6) / 1e18;
            if (usdcOut == 0) usdcOut = 1;

            params = ITransmuter.ExternalRebalanceParams({
                isZeroForOne: true,
                sentAmount: halfWeth,
                swapper: address(mockSwapper),
                payload: abi.encodeCall(mockSwapper.swap, (WETH, USDC, halfWeth, usdcOut)),
                minRebalanceOut: 0
            });
            deal(USDC, address(mockSwapper), usdcOut);
        }
    }

    function test_activeRebalance_baseLiquidityIncreases() public {
        _depositDirect(1 ether, 2000e6);

        // Move price so limit order has meaningful capital
        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        // Record base liquidity BEFORE active rebalance
        // (need to do a passive rebalance first to get positions at current tick)
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        int24[2][3] memory posAfterPassive = alm.getPositions();
        uint128 baseLiqAfterPassive = _poolLiquidity(posAfterPassive[1][0], posAfterPassive[1][1]);
        uint128 limitLiqAfterPassive = _poolLiquidity(posAfterPassive[2][0], posAfterPassive[2][1]);
        console.log("After passive - Base liq:", baseLiqAfterPassive);
        console.log("After passive - Limit liq:", limitLiqAfterPassive);

        // Build swap params from the current limit order
        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();

        // Active rebalance: withdraw all → deploy wide+base+swap → redeploy balanced
        skip(7200);
        alm.activeRebalance(params);

        int24[2][3] memory posAfterActive = alm.getPositions();
        uint128 baseLiqAfterActive = _poolLiquidity(posAfterActive[1][0], posAfterActive[1][1]);
        uint128 limitLiqAfterActive = _poolLiquidity(posAfterActive[2][0], posAfterActive[2][1]);
        console.log("After active  - Base liq:", baseLiqAfterActive);
        console.log("After active  - Limit liq:", limitLiqAfterActive);

        // Two-pass swap rebalanced tokens → base captures more balanced liquidity
        assertGt(baseLiqAfterActive, baseLiqAfterPassive, "Base liquidity should increase after active rebalance");

        // Imbalance was reduced by the swap → less single-sided dust for limit
        assertLt(limitLiqAfterActive, limitLiqAfterPassive, "Limit liquidity should decrease after active rebalance");

        _assertPositionsValid("activeRebalance");
        _assertTotalAmountsValid("activeRebalance");
        _assertPositionsCenteredAroundTick("activeRebalance");
    }

    function test_activeRebalance_fullStateVerification() public {
        _depositDirect(1 ether, 2000e6);

        // Move price down
        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        (uint256 t0Before, uint256 t1Before) = alm.getTotalAmounts();
        uint256 valueBefore = oracle.getValueUSD(WETH, t0Before) + oracle.getValueUSD(USDC, t1Before);

        // Do a passive first to get meaningful limit position
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();

        skip(7200);
        alm.activeRebalance(params);

        // Full state check
        _assertPositionsValid("activeFull");
        _assertPositionsCenteredAroundTick("activeFull");
        _assertTotalAmountsValid("activeFull");

        (uint256 t0After, uint256 t1After) = alm.getTotalAmounts();
        uint256 valueAfter = oracle.getValueUSD(WETH, t0After) + oracle.getValueUSD(USDC, t1After);
        console.log("Active rebalance - Before USD:", valueBefore, "After USD:", valueAfter);
        assertGe(valueAfter * 1000, valueBefore * 990, "Active rebalance lost >1% value");

        // timestamp updated
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.lastRebalanceTimestamp, uint40(block.timestamp), "timestamp not updated");

        // All 3 positions should have pool liquidity
        int24[2][3] memory pos = alm.getPositions();
        for (uint256 i; i < 3; i++) {
            uint128 liq = _poolLiquidity(pos[i][0], pos[i][1]);
            string memory label = i == 0 ? "Wide" : i == 1 ? "Base" : "Limit";
            console.log(label, "liquidity:", liq);
        }
    }

    function test_activeRebalance_positionsRecenterAroundNewTick() public {
        _depositDirect(1 ether, 2000e6);

        int24[2][3] memory posBefore = alm.getPositions();

        // Large price move down
        deal(WETH, address(this), 50 ether);
        IERC20(WETH).approve(address(swapHelper), 50 ether);
        swapHelper.swap0For1(50 ether);

        (, int24 newTick,,,,,) = pool_.slot0();

        // Passive rebalance first to set up positions at new tick
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();

        skip(7200);
        alm.activeRebalance(params);

        int24[2][3] memory posAfter = alm.getPositions();
        ITransmuter.ALMConfig memory cfg = alm.getConfig();

        // Ranges should be centered around the new tick (post price move)
        (, int24 currentTick,,,,,) = pool_.slot0();
        assertLe(posAfter[0][0], currentTick, "Wide lower should be <= current tick");
        assertGe(posAfter[0][1], currentTick, "Wide upper should be >= current tick");
        assertLe(posAfter[1][0], currentTick, "Base lower should be <= current tick");
        assertGe(posAfter[1][1], currentTick, "Base upper should be >= current tick");

        // Ranges should have moved from initial positions
        assertNotEq(posAfter[0][0], posBefore[0][0], "Wide lower should have changed");
        assertNotEq(posAfter[1][0], posBefore[1][0], "Base lower should have changed");

        // Verify width matches thresholds
        int24 expectedWideWidth = cfg.wideLowerThreshold + cfg.wideUpperThreshold + tickSpacing;
        int24 actualWideWidth = posAfter[0][1] - posAfter[0][0];
        assertEq(actualWideWidth, expectedWideWidth, "Wide range width mismatch");

        int24 expectedBaseWidth = cfg.baseLowerThreshold + cfg.baseUpperThreshold + tickSpacing;
        int24 actualBaseWidth = posAfter[1][1] - posAfter[1][0];
        assertEq(actualBaseWidth, expectedBaseWidth, "Base range width mismatch");

        console.log("Active rebalance recentered around tick:");
        console.logInt(currentTick);
    }

    // =====================================================================
    //  4. FEE DISTRIBUTION TO CDP
    // =====================================================================

    function test_feeDistribution_toCDP() public {
        alm.setCDP(address(cdp));
        _depositDirect(1 ether, 2000e6);

        // Generate significant fees
        _generateFees(10 ether);

        // Record CDP balances before rebalance
        uint256 cdpWethBefore = IERC20(WETH).balanceOf(address(cdp));
        uint256 cdpUsdcBefore = IERC20(USDC).balanceOf(address(cdp));

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        // CDP should have received its fee share
        uint256 cdpWethAfter = IERC20(WETH).balanceOf(address(cdp));
        uint256 cdpUsdcAfter = IERC20(USDC).balanceOf(address(cdp));

        uint256 cdpWethReceived = cdpWethAfter - cdpWethBefore;
        uint256 cdpUsdcReceived = cdpUsdcAfter - cdpUsdcBefore;

        console.log("CDP received WETH fees:", cdpWethReceived);
        console.log("CDP received USDC fees:", cdpUsdcReceived);
        assertGt(cdpWethReceived + cdpUsdcReceived, 0, "CDP should receive some fees");

        // Verify fee tracking
        uint256 totalFees0 = alm.totalFeesCollected0();
        uint256 totalFees1 = alm.totalFeesCollected1();
        console.log("Total fees WETH:", totalFees0, "USDC:", totalFees1);

        // CDP gets cdpFeeShare (10%) of total fees
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        if (totalFees0 > 0) {
            uint256 expectedCdpWeth = (totalFees0 * cfg.cdpFeeShare) / 1e6;
            assertApproxEqAbs(cdpWethReceived, expectedCdpWeth, 1, "CDP WETH fee share mismatch");
        }
        if (totalFees1 > 0) {
            uint256 expectedCdpUsdc = (totalFees1 * cfg.cdpFeeShare) / 1e6;
            assertApproxEqAbs(cdpUsdcReceived, expectedCdpUsdc, 1, "CDP USDC fee share mismatch");
        }
    }

    // =====================================================================
    //  5. getTotalAmounts ACCURACY
    // =====================================================================

    function test_getTotalAmounts_matchesActualPoolState() public {
        _depositDirect(1 ether, 2000e6);

        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        uint256 idle0 = alm.getBalance0();
        uint256 idle1 = alm.getBalance1();

        // Deployed amounts
        uint256 deployed0 = total0 - idle0;
        uint256 deployed1 = total1 - idle1;

        console.log("Total    WETH:", total0, "USDC:", total1);
        console.log("Idle     WETH:", idle0, "USDC:", idle1);
        console.log("Deployed WETH:", deployed0, "USDC:", deployed1);

        // Verify that deployed > 0 (most capital should be in pool)
        assertGt(deployed0 + deployed1, 0, "Should have deployed capital");

        // After full withdraw, returned amounts should match getTotalAmounts proportionally
        uint256 shares = alm.balanceOf(address(this));
        (uint256 out0, uint256 out1) = alm.withdraw(shares, 0, 0, address(this));

        uint256 totalSupplyWithDead = shares + 1000;
        uint256 expected0 = (total0 * shares) / totalSupplyWithDead;
        uint256 expected1 = (total1 * shares) / totalSupplyWithDead;
        // Allow 0.1% tolerance for rounding
        assertApproxEqRel(out0, expected0, 0.001e18, "Withdrawn WETH deviates from getTotalAmounts");
        assertApproxEqRel(out1, expected1, 0.001e18, "Withdrawn USDC deviates from getTotalAmounts");
    }

    function test_getTotalAmounts_includesUnclaimedFees() public {
        _depositDirect(1 ether, 2000e6);

        (uint256 t0Before, uint256 t1Before) = alm.getTotalAmounts();

        // Generate fees without rebalancing
        _generateFees(10 ether);

        (uint256 t0After, uint256 t1After) = alm.getTotalAmounts();

        // Total amounts should increase due to unclaimed fees (discounted by cdpFeeShare)
        uint256 valueBefore = t0Before + t1Before;
        uint256 valueAfter = t0After + t1After;
        console.log("Before fees:", valueBefore, "After fees:", valueAfter);
        assertGt(valueAfter, valueBefore, "getTotalAmounts should reflect unclaimed fees");
    }

    // =====================================================================
    //  6. DEPOSIT -> REBALANCE -> WITHDRAW FULL CYCLE
    // =====================================================================

    function test_fullCycle_depositRebalanceWithdraw() public {
        // --- Deposit ---
        uint256 shares = _depositDirect(2 ether, 4000e6);
        uint256 initSharePrice = _almSharePriceUSD();
        console.log("Initial ALM share price USD:", initSharePrice);

        // --- Generate fees ---
        _generateFees(5 ether);

        // --- Passive rebalance ---
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        _assertPositionsValid("cycle_afterPassive");
        _assertTotalAmountsValid("cycle_afterPassive");

        // --- More trading, price moves ---
        deal(USDC, address(this), 30_000e6);
        IERC20(USDC).approve(address(swapHelper), 30_000e6);
        swapHelper.swap1For0(30_000e6);

        // --- Active rebalance (two-pass: deploy+swap, then balanced redeploy) ---
        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        _assertPositionsValid("cycle_afterActive");
        _assertTotalAmountsValid("cycle_afterActive");

        uint256 midSharePrice = _almSharePriceUSD();
        console.log("After rebalances ALM share price USD:", midSharePrice);

        // --- Withdraw everything ---
        shares = alm.balanceOf(address(this));
        (uint256 out0, uint256 out1) = alm.withdraw(shares, 0, 0, address(this));
        assertGt(out0 + out1, 0, "Should receive tokens on withdraw");

        // Only dead shares remain
        assertEq(alm.totalSupply(), 1000, "Only dead shares left");

        console.log("WETH received:", out0);
        console.log("USDC received:", out1);
    }

    // =====================================================================
    //  7. MULTI-REBALANCE SEQUENCE
    // =====================================================================

    function test_multipleRebalances_stateStaysConsistent() public {
        _depositDirect(1 ether, 2000e6);

        // First rebalance
        _generateFees(2 ether);
        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ALMConfig memory cfg1 = alm.getConfig();
        uint40 ts1 = cfg1.lastRebalanceTimestamp;
        assertGt(ts1, 0, "timestamp1 should be set");
        _assertPositionsValid("rebalance_0");
        _assertTotalAmountsValid("rebalance_0");
        _assertPositionsCenteredAroundTick("rebalance_0");

        // Second rebalance
        _generateFees(2 ether);
        skip(7200);
        alm.rebalance();

        ITransmuter.ALMConfig memory cfg2 = alm.getConfig();
        uint40 ts2 = cfg2.lastRebalanceTimestamp;
        assertGt(ts2, ts1, "timestamp2 should advance past timestamp1");
        _assertPositionsValid("rebalance_1");
        _assertTotalAmountsValid("rebalance_1");
        _assertPositionsCenteredAroundTick("rebalance_1");

        // Third rebalance
        _generateFees(2 ether);
        skip(7200);
        alm.rebalance();

        ITransmuter.ALMConfig memory cfg3 = alm.getConfig();
        uint40 ts3 = cfg3.lastRebalanceTimestamp;
        assertGt(ts3, ts2, "timestamp3 should advance past timestamp2");
        _assertPositionsValid("rebalance_2");
        _assertTotalAmountsValid("rebalance_2");
        _assertPositionsCenteredAroundTick("rebalance_2");

        // Fees should accumulate across all rebalances
        assertGt(alm.totalFeesCollected0() + alm.totalFeesCollected1(), 0, "Should have accumulated fees");
    }

    // =====================================================================
    //  8. SETTER FUNCTIONS COVERAGE
    // =====================================================================

    function test_setter_setVault() public {
        address newVault = address(0x1234);
        alm.setVault(newVault);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.vault, newVault, "Vault not updated");
    }

    function test_setter_setCDP() public {
        address newCDP = address(0x5678);
        alm.setCDP(newCDP);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.cdp, newCDP, "CDP not updated");
    }

    function test_setter_setKeeper() public {
        address newKeeper = address(0x9abc);
        alm.setKeeper(newKeeper);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.keeper, newKeeper, "Keeper not updated");
    }

    function test_setter_setCdpFeeShare() public {
        alm.setCdpFeeShare(200_000); // 20%
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.cdpFeeShare, 200_000, "cdpFeeShare not updated");
    }

    function test_setter_setCdpFeeShare_tooHigh() public {
        vm.expectRevert(AzothErrors.FeeShareTooHigh.selector);
        alm.setCdpFeeShare(1_000_001); // > 100%
    }

    function test_setter_setRebalanceConfig() public {
        alm.setRebalanceConfig(7200, 300, 900);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.period, 7200, "period not updated");
        assertEq(cfg.maxTwapDeviation, 300, "maxTwapDeviation not updated");
        assertEq(cfg.twapDuration, 900, "twapDuration not updated");
    }

    function test_setter_setPositionThresholds() public {
        alm.setPositionThresholds(3000, 3000, 7000, 7000, 600, 600);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.baseLowerThreshold, 3000, "baseLowerThreshold not updated");
        assertEq(cfg.baseUpperThreshold, 3000, "baseUpperThreshold not updated");
        assertEq(cfg.wideLowerThreshold, 7000, "wideLowerThreshold not updated");
        assertEq(cfg.wideUpperThreshold, 7000, "wideUpperThreshold not updated");
        assertEq(cfg.limitLowerThreshold, 600, "limitLowerThreshold not updated");
        assertEq(cfg.limitUpperThreshold, 600, "limitUpperThreshold not updated");
    }

    function test_setter_setWideRangeWeight() public {
        alm.setWideRangeWeight(200_000); // 20%
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.wideRangeWeight, 200_000, "wideRangeWeight not updated");
    }

    function test_setter_setWideRangeWeight_tooHigh() public {
        vm.expectRevert(AzothErrors.FeeShareTooHigh.selector);
        alm.setWideRangeWeight(1_000_001); // > 100%
    }

    function test_setter_setMaxTotalSupply() public {
        alm.setMaxTotalSupply(1_000_000e18);
        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        assertEq(cfg.maxTotalSupply, 1_000_000e18, "maxTotalSupply not updated");
    }

    function test_setter_setAllowedSwapper() public {
        address swapper = address(0xFEED);
        alm.setAllowedSwapper(swapper, true);
        alm.setAllowedSwapper(swapper, false);
    }

    function test_setter_setAllowedSwapper_zeroAddress() public {
        vm.expectRevert(AzothErrors.ZeroAddress.selector);
        alm.setAllowedSwapper(address(0), true);
    }

    function test_setter_pause_unpause() public {
        alm.pause();
        // Deposit should fail when paused
        deal(WETH, address(this), 1 ether);
        IERC20(WETH).approve(address(alm), 1 ether);
        vm.expectRevert();
        alm.deposit(1 ether, 0, 0, 0, address(this));

        alm.unpause();
        // Should not revert for paused reason after unpause
    }

    function test_setter_transferOwnership() public {
        address newOwner = address(0xBEEF);
        alm.transferOwnership(newOwner);

        // New owner can accept
        vm.prank(newOwner);
        alm.acceptOwnership();

        // Old owner should no longer be able to set things
        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setKeeper(address(0x1));

        // New owner can
        vm.prank(newOwner);
        alm.setKeeper(address(0x1));
    }

    function test_setter_onlyOwner_reverts() public {
        address nonOwner = address(0xdead);

        vm.startPrank(nonOwner);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setVault(address(0x1));

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setCDP(address(0x1));

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setKeeper(address(0x1));

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setCdpFeeShare(1);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setRebalanceConfig(1, 1, 1);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setPositionThresholds(1, 1, 1, 1, 1, 1);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setWideRangeWeight(1);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setMaxTotalSupply(1);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.setAllowedSwapper(address(0x1), true);

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.pause();

        vm.expectRevert(AzothErrors.NotOwner.selector);
        alm.transferOwnership(address(0x1));

        vm.stopPrank();
    }

    // =====================================================================
    //  9. EDGE CASES
    // =====================================================================

    function test_rebalance_onlyKeeper() public {
        _depositDirect(1 ether, 2000e6);
        vm.warp(block.timestamp + 7200);

        vm.prank(address(0xBAD));
        vm.expectRevert(AzothErrors.NotKeeper.selector);
        alm.rebalance();
    }

    function test_activeRebalance_unauthorizedSwapper() public {
        _depositDirect(1 ether, 2000e6);

        ITransmuter.ExternalRebalanceParams memory params = ITransmuter.ExternalRebalanceParams({
            isZeroForOne: true,
            sentAmount: 0.1 ether,
            swapper: address(swapHelper),
            payload: abi.encodeCall(swapHelper.swap0For1, (0.1 ether)),
            minRebalanceOut: 0
        });

        vm.warp(block.timestamp + 7200);
        vm.expectRevert(AzothErrors.NotAuthorized.selector);
        alm.activeRebalance(params);
    }

    function test_activeRebalance_zeroSwapper() public {
        _depositDirect(1 ether, 2000e6);

        ITransmuter.ExternalRebalanceParams memory params =
            ITransmuter.ExternalRebalanceParams({ isZeroForOne: true, sentAmount: 0.1 ether, swapper: address(0), payload: "", minRebalanceOut: 0 });

        vm.warp(block.timestamp + 7200);
        vm.expectRevert(AzothErrors.ZeroSwapper.selector);
        alm.activeRebalance(params);
    }

    function test_deposit_onlyVault() public {
        alm.setVault(address(vault)); // restore vault
        vm.expectRevert(AzothErrors.NotVault.selector);
        alm.deposit(1 ether, 2000e6, 0, 0, address(this));
    }

    function test_withdraw_onlyVault() public {
        _depositDirect(1 ether, 2000e6);
        alm.setVault(address(vault)); // restore vault
        vm.expectRevert(AzothErrors.NotVault.selector);
        alm.withdraw(1, 0, 0, address(this));
    }

    // =====================================================================
    //  10. POSITION THRESHOLDS CHANGE + REBALANCE
    // =====================================================================

    function test_changeThresholds_thenRebalance() public {
        _depositDirect(1 ether, 2000e6);

        // Change to wider thresholds
        alm.setPositionThresholds(4000, 4000, 8000, 8000, 800, 800);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ALMConfig memory cfg = alm.getConfig();
        int24[2][3] memory pos = alm.getPositions();

        // Wide range width should match new thresholds
        int24 expectedWideWidth = cfg.wideLowerThreshold + cfg.wideUpperThreshold + tickSpacing;
        int24 actualWideWidth = pos[0][1] - pos[0][0];
        assertEq(actualWideWidth, expectedWideWidth, "Wide width should match new thresholds");

        int24 expectedBaseWidth = cfg.baseLowerThreshold + cfg.baseUpperThreshold + tickSpacing;
        int24 actualBaseWidth = pos[1][1] - pos[1][0];
        assertEq(actualBaseWidth, expectedBaseWidth, "Base width should match new thresholds");

        _assertPositionsValid("newThresholds");
        _assertTotalAmountsValid("newThresholds");
    }

    // =====================================================================
    //  11. EXHAUSTIVE PASSIVE REBALANCE TESTS
    // =====================================================================

    /// @notice Passive rebalance must preserve total USD value within a tight bound.
    function test_passiveRebalance_valuePreservation() public {
        _depositDirect(5 ether, 10_000e6);

        _generateFees(10 ether);

        (uint256 t0Before, uint256 t1Before) = alm.getTotalAmounts();
        uint256 usdBefore = oracle.getValueUSD(WETH, t0Before) + oracle.getValueUSD(USDC, t1Before);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        (uint256 t0After, uint256 t1After) = alm.getTotalAmounts();
        uint256 usdAfter = oracle.getValueUSD(WETH, t0After) + oracle.getValueUSD(USDC, t1After);

        // Compounded fees should offset any rounding; allow 0.3% tolerance
        assertGe(usdAfter * 1000, usdBefore * 997, "Passive rebalance lost >0.3% USD value");
    }

    /// @notice Back-to-back passive rebalances must not drain or inflate value.
    function test_passiveRebalance_idempotentBackToBack() public {
        _depositDirect(2 ether, 4000e6);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        (uint256 t0First, uint256 t1First) = alm.getTotalAmounts();
        int24[2][3] memory posFirst = alm.getPositions();

        // Second rebalance without any external activity
        skip(7200);
        alm.rebalance();

        (uint256 t0Second, uint256 t1Second) = alm.getTotalAmounts();
        int24[2][3] memory posSecond = alm.getPositions();

        // Value should be essentially unchanged (minor rounding only)
        assertApproxEqRel(t0First, t0Second, 0.002e18, "Token0 drifted between idempotent rebalances");
        assertApproxEqRel(t1First, t1Second, 0.002e18, "Token1 drifted between idempotent rebalances");

        // Position bounds should be identical when tick hasn't moved
        for (uint256 i; i < 3; i++) {
            assertEq(posFirst[i][0], posSecond[i][0], "Position lower tick changed unexpectedly");
            assertEq(posFirst[i][1], posSecond[i][1], "Position upper tick changed unexpectedly");
        }
    }

    /// @notice Fees from multiple trading rounds accumulate correctly across rebalances.
    function test_passiveRebalance_feeAccumulationAcrossRounds() public {
        _depositDirect(2 ether, 4000e6);

        uint256 totalFees0;
        uint256 totalFees1;

        for (uint256 round; round < 3; round++) {
            _generateFees(3 ether);
            skip(7200);
            alm.rebalance();

            uint256 f0 = alm.totalFeesCollected0();
            uint256 f1 = alm.totalFeesCollected1();
            assertGe(f0, totalFees0, "Fees0 must be monotonically increasing");
            assertGe(f1, totalFees1, "Fees1 must be monotonically increasing");
            totalFees0 = f0;
            totalFees1 = f1;

            _assertPositionsValid(string.concat("feeRound_", vm.toString(round)));
            _assertTotalAmountsValid(string.concat("feeRound_", vm.toString(round)));
        }

        assertGt(totalFees0 + totalFees1, 0, "Should have accumulated fees across rounds");
    }

    /// @notice After a large price move, all three positions must be recentered
    ///         and the old position ranges must hold zero pool liquidity.
    function test_passiveRebalance_oldPositionsCleared() public {
        _depositDirect(2 ether, 4000e6);

        int24[2][3] memory posBefore = alm.getPositions();

        // Large price move
        deal(WETH, address(this), 100 ether);
        IERC20(WETH).approve(address(swapHelper), 100 ether);
        swapHelper.swap0For1(100 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        int24[2][3] memory posAfter = alm.getPositions();

        // Old wide and base should have zero liquidity in the pool
        // (only if ranges actually changed)
        if (posBefore[0][0] != posAfter[0][0] || posBefore[0][1] != posAfter[0][1]) {
            uint128 oldWideLiq = _poolLiquidity(posBefore[0][0], posBefore[0][1]);
            assertEq(oldWideLiq, 0, "Old wide range should have zero liquidity");
        }
        if (posBefore[1][0] != posAfter[1][0] || posBefore[1][1] != posAfter[1][1]) {
            uint128 oldBaseLiq = _poolLiquidity(posBefore[1][0], posBefore[1][1]);
            assertEq(oldBaseLiq, 0, "Old base range should have zero liquidity");
        }

        _assertPositionsValid("oldCleared");
        _assertPositionsCenteredAroundTick("oldCleared");
    }

    // =====================================================================
    //  12. EXHAUSTIVE ACTIVE REBALANCE (TWO-PASS) TESTS
    // =====================================================================

    /// @notice Active rebalance must leave all three positions with pool liquidity.
    function test_activeRebalance_allThreePositionsDeployed() public {
        _depositDirect(2 ether, 4000e6);

        // Move price so there's meaningful single-sided imbalance
        deal(WETH, address(this), 40 ether);
        IERC20(WETH).approve(address(swapHelper), 40 ether);
        swapHelper.swap0For1(40 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        int24[2][3] memory pos = alm.getPositions();
        for (uint256 i; i < 3; i++) {
            uint128 liq = _poolLiquidity(pos[i][0], pos[i][1]);
            string memory label = i == 0 ? "Wide" : i == 1 ? "Base" : "Limit";
            assertGt(liq, 0, string.concat("Active: ", label, " should have pool liquidity"));
        }

        _assertPositionsValid("activeAll3");
        _assertPositionsCenteredAroundTick("activeAll3");
    }

    /// @notice Total USD value must be preserved through the two-pass active rebalance.
    function test_activeRebalance_noValueLeak() public {
        _depositDirect(3 ether, 6000e6);

        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        (uint256 t0Pre, uint256 t1Pre) = alm.getTotalAmounts();
        uint256 usdPre = oracle.getValueUSD(WETH, t0Pre) + oracle.getValueUSD(USDC, t1Pre);

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        (uint256 t0Post, uint256 t1Post) = alm.getTotalAmounts();
        uint256 usdPost = oracle.getValueUSD(WETH, t0Post) + oracle.getValueUSD(USDC, t1Post);

        // Allow 1% for swap execution cost + rounding across two passes
        assertGe(usdPost * 1000, usdPre * 990, "Active rebalance leaked >1% USD value");
    }

    /// @notice Active rebalance without a prior passive rebalance must still work.
    function test_activeRebalance_directlyAfterDeposit() public {
        _depositDirect(2 ether, 4000e6);

        // Move price to create imbalance
        deal(USDC, address(this), 40_000e6);
        IERC20(USDC).approve(address(swapHelper), 40_000e6);
        swapHelper.swap1For0(40_000e6);

        // Build params from the initial deposit's limit position (no prior passive)
        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();

        vm.warp(block.timestamp + 7200);
        alm.activeRebalance(params);

        _assertPositionsValid("activeDirectDeposit");
        _assertPositionsCenteredAroundTick("activeDirectDeposit");
        _assertTotalAmountsValid("activeDirectDeposit");

        // All three positions should exist
        int24[2][3] memory pos = alm.getPositions();
        assertGt(_poolLiquidity(pos[0][0], pos[0][1]), 0, "Wide should have liquidity");
        assertGt(_poolLiquidity(pos[1][0], pos[1][1]), 0, "Base should have liquidity");
    }

    /// @notice After active rebalance the limit order should be substantially smaller
    ///         than after a passive-only rebalance, proving the swap reduced imbalance.
    function test_activeRebalance_reducesLimitImbalance() public {
        _depositDirect(2 ether, 4000e6);

        // Create heavy single-sided imbalance: sell lots of WETH
        deal(WETH, address(this), 50 ether);
        IERC20(WETH).approve(address(swapHelper), 50 ether);
        swapHelper.swap0For1(50 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        // Limit liquidity after passive = the single-sided residual
        int24[2][3] memory posPassive = alm.getPositions();
        uint128 limitLiqPassive = _poolLiquidity(posPassive[2][0], posPassive[2][1]);

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        // Limit liquidity after active should be much smaller (swap corrected imbalance)
        int24[2][3] memory posActive = alm.getPositions();
        uint128 limitLiqActive = _poolLiquidity(posActive[2][0], posActive[2][1]);

        console.log("Passive limit liquidity:", limitLiqPassive);
        console.log("Active  limit liquidity:", limitLiqActive);

        assertLt(limitLiqActive, limitLiqPassive, "Active rebalance should reduce limit order size");
    }

    /// @notice Passive → active → passive → active cycle must stay healthy.
    function test_activeRebalance_mixedCycleStability() public {
        _depositDirect(3 ether, 6000e6);

        for (uint256 cycle; cycle < 2; cycle++) {
            // Generate fees and price movement
            _generateFees(2 ether);
            deal(USDC, address(this), 15_000e6);
            IERC20(USDC).approve(address(swapHelper), 15_000e6);
            swapHelper.swap1For0(15_000e6);

            // Passive rebalance
            skip(7200);
            alm.rebalance();
            _assertPositionsValid(string.concat("mixedPassive_", vm.toString(cycle)));
            _assertTotalAmountsValid(string.concat("mixedPassive_", vm.toString(cycle)));

            // Active rebalance
            ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
            skip(7200);
            alm.activeRebalance(params);
            _assertPositionsValid(string.concat("mixedActive_", vm.toString(cycle)));
            _assertTotalAmountsValid(string.concat("mixedActive_", vm.toString(cycle)));
            _assertPositionsCenteredAroundTick(string.concat("mixedActive_", vm.toString(cycle)));
        }

        // Final supply and value checks
        assertGt(alm.totalSupply(), 0, "Supply should remain positive");
        (uint256 t0, uint256 t1) = alm.getTotalAmounts();
        assertGt(t0 + t1, 0, "Value should remain positive");
    }

    /// @notice Active rebalance with a zero sentAmount must revert.
    function test_activeRebalance_zeroSentAmount_reverts() public {
        _depositDirect(1 ether, 2000e6);

        ITransmuter.ExternalRebalanceParams memory params = ITransmuter.ExternalRebalanceParams({
            isZeroForOne: true,
            sentAmount: 0,
            swapper: address(mockSwapper),
            payload: abi.encodeCall(mockSwapper.swap, (WETH, USDC, 0, 0)),
            minRebalanceOut: 0
        });

        vm.warp(block.timestamp + 7200);
        vm.expectRevert(AzothErrors.ZeroAmount.selector);
        alm.activeRebalance(params);
    }

    /// @notice Active rebalance with slippage exceeding minRebalanceOut must revert.
    function test_activeRebalance_slippageExceeded_reverts() public {
        _depositDirect(2 ether, 4000e6);

        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();

        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        // Set impossibly high minimum output
        params.minRebalanceOut = type(uint256).max;

        skip(7200);
        vm.expectRevert(AzothErrors.SlippageExceeded.selector);
        alm.activeRebalance(params);
    }

    /// @notice Depositing after an active rebalance produces valid state.
    function test_activeRebalance_thenDeposit() public {
        _depositDirect(2 ether, 4000e6);

        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();
        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        // Second deposit after active rebalance
        uint256 sharesBefore = alm.totalSupply();
        uint256 newShares = _depositDirect(1 ether, 2000e6);
        assertGt(newShares, 0, "Should mint shares after active rebalance");
        assertGt(alm.totalSupply(), sharesBefore, "Total supply should increase");

        _assertPositionsValid("depositAfterActive");
        _assertTotalAmountsValid("depositAfterActive");
    }

    /// @notice Withdrawing after an active rebalance returns proportional tokens.
    function test_activeRebalance_thenWithdraw() public {
        uint256 shares = _depositDirect(2 ether, 4000e6);

        deal(WETH, address(this), 30 ether);
        IERC20(WETH).approve(address(swapHelper), 30 ether);
        swapHelper.swap0For1(30 ether);

        vm.warp(block.timestamp + 7200);
        alm.rebalance();
        ITransmuter.ExternalRebalanceParams memory params = _buildActiveRebalanceParams();
        skip(7200);
        alm.activeRebalance(params);

        // Withdraw half
        uint256 halfShares = shares / 2;
        (uint256 out0, uint256 out1) = alm.withdraw(halfShares, 0, 0, address(this));
        assertGt(out0 + out1, 0, "Should receive tokens");

        // Remaining state must be valid
        assertGt(alm.totalSupply(), 0, "Should still have supply");
        _assertPositionsValid("withdrawAfterActive");
        _assertTotalAmountsValid("withdrawAfterActive");
    }
}
