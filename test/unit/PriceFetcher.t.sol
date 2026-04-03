// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AzothTestBase } from "../../test/AzothTestBase.sol";
import { PriceFetcher, AggregatorV3Interface } from "../../src/libraries/PriceFetcher.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";

/// @dev Harness to expose internal PriceFetcher functions as public for testing.
contract PriceFetcherHarness {
    function readUSD(address feed) external view returns (uint256) {
        return PriceFetcher.readUSD(feed);
    }

    function twapTick(address pool, uint32 windowSeconds) external view returns (int24) {
        return PriceFetcher.twapTick(IUniswapV3Pool(pool), windowSeconds);
    }
}

contract PriceFetcherTest is AzothTestBase {
    PriceFetcherHarness harness;

    function setUp() public override {
        super.setUp();
        harness = new PriceFetcherHarness();
    }

    // ═══════════════════════════════════════════════════════════════
    //  readUSD
    // ═══════════════════════════════════════════════════════════════

    function test_readUSD_returnsCorrectPrice() public view {
        uint256 ethPrice = harness.readUSD(FEED_ETH_USD);
        // At the fork block, ETH should be in a plausible range ($1800-$3500)
        assertGt(ethPrice, 1800e18, "ETH price too low");
        assertLt(ethPrice, 3500e18, "ETH price too high");
    }

    function test_readUSD_normalizesTo18Decimals() public view {
        uint256 ethPrice = harness.readUSD(FEED_ETH_USD);
        // Chainlink ETH/USD has 8 decimals, so readUSD multiplies by 1e10
        // Result should be > 1e18 (i.e., more than $1)
        assertGt(ethPrice, 1e18, "Price should be well above 1e18 for ETH");

        // Verify USDC/USD feed is close to $1 (1e18)
        uint256 usdcPrice = harness.readUSD(FEED_USDC_USD);
        // USDC should be roughly $1 -- within 0.5%
        assertGt(usdcPrice, 0.995e18, "USDC price too low");
        assertLt(usdcPrice, 1.005e18, "USDC price too high");
    }

    // ═══════════════════════════════════════════════════════════════
    //  twapTick
    // ═══════════════════════════════════════════════════════════════

    function test_twapTick_matchesManualCalculation() public view {
        uint32 window = 1800; // 30 minutes

        // Manual calculation via pool.observe
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = IUniswapV3Pool(UNI_POOL).observe(secondsAgos);

        int56 delta = tickCumulatives[1] - tickCumulatives[0];
        int24 expectedTick = int24(delta / int56(uint56(window)));
        if (delta < 0 && (delta % int56(uint56(window)) != 0)) expectedTick--;

        int24 actualTick = harness.twapTick(UNI_POOL, window);
        assertEq(actualTick, expectedTick, "TWAP tick mismatch");
    }

    function test_twapTick_differentWindows() public view {
        int24 tick30min = harness.twapTick(UNI_POOL, 1800);
        int24 tick5min = harness.twapTick(UNI_POOL, 300);

        // Both should be in a plausible tick range for ETH/USDC (negative ticks expected)
        // They may differ due to different averaging windows
        // We just verify both return without reverting and are in a reasonable range
        assertTrue(tick30min != 0 || tick5min != 0, "At least one tick should be non-zero");

        // The absolute tick values should be within a plausible range for ETH/USDC pool
        // ETH/USDC 0.05% pool ticks are typically around -195000 to -200000
        assertTrue(tick30min < 0, "ETH/USDC tick should be negative");
        assertTrue(tick5min < 0, "ETH/USDC tick should be negative");
    }

    // ═══════════════════════════════════════════════════════════════
    //  readUSD — additional
    // ═══════════════════════════════════════════════════════════════

    function test_readUSD_usdcFeedReturnsNearOne() public view {
        uint256 usdcPrice = harness.readUSD(FEED_USDC_USD);
        // USDC should be within 1% of $1
        assertGt(usdcPrice, 0.99e18, "USDC price too low");
        assertLt(usdcPrice, 1.01e18, "USDC price too high");
    }

    function test_readUSD_negativePriceReverts() public {
        address mockFeed = makeAddr("mockFeed");

        // Mock decimals() to return 8
        vm.mockCall(mockFeed, abi.encodeWithSignature("decimals()"), abi.encode(uint8(8)));

        // Mock latestRoundData() to return negative price
        vm.mockCall(mockFeed, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), int256(-100e8), block.timestamp, block.timestamp, uint80(1)));

        vm.expectRevert(PriceFetcher.NegativePrice.selector);
        harness.readUSD(mockFeed);
    }

    function test_readUSD_stalePriceReverts() public {
        address mockFeed = makeAddr("mockFeed");

        // Mock decimals() to return 8
        vm.mockCall(mockFeed, abi.encodeWithSignature("decimals()"), abi.encode(uint8(8)));

        // Mock latestRoundData() with updatedAt far in the past (> 86400 seconds ago)
        uint256 staleTimestamp = block.timestamp - 86_401;
        vm.mockCall(mockFeed, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), int256(2000e8), staleTimestamp, staleTimestamp, uint80(1)));

        vm.expectRevert(PriceFetcher.StalePrice.selector);
        harness.readUSD(mockFeed);
    }

    function test_readUSD_zeroPriceReverts() public {
        address mockFeed = makeAddr("mockFeed");

        vm.mockCall(mockFeed, abi.encodeWithSignature("decimals()"), abi.encode(uint8(8)));

        // Mock latestRoundData() to return price = 0
        vm.mockCall(mockFeed, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), int256(0), block.timestamp, block.timestamp, uint80(1)));

        vm.expectRevert(PriceFetcher.NegativePrice.selector);
        harness.readUSD(mockFeed);
    }

    // ═══════════════════════════════════════════════════════════════
    //  twapTick — additional
    // ═══════════════════════════════════════════════════════════════

    function test_twapTick_shortWindow() public view {
        // 60-second TWAP should still return a valid tick
        int24 tick60s = harness.twapTick(UNI_POOL, 60);
        assertTrue(tick60s < 0, "ETH/USDC short-window tick should be negative");
    }
}
