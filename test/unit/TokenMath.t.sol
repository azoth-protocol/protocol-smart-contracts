// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import { TokenMath } from "../../src/libraries/TokenMath.sol";

/// @dev Harness to expose internal TokenMath functions as public for testing.
contract TokenMathHarness {
    function normalize(uint256 amount, uint8 dec) external pure returns (uint256) {
        return TokenMath.normalize(amount, dec);
    }

    function denormalize(uint256 wad, uint8 dec) external pure returns (uint256) {
        return TokenMath.denormalize(wad, dec);
    }

    function toUSD(uint256 amount, uint256 priceUSD, uint8 dec) external pure returns (uint256) {
        return TokenMath.toUSD(amount, priceUSD, dec);
    }

    function fromUSD(uint256 valueWAD, uint256 priceUSD, uint8 dec) external pure returns (uint256) {
        return TokenMath.fromUSD(valueWAD, priceUSD, dec);
    }
}

contract TokenMathTest is Test {
    TokenMathHarness h;

    function setUp() public {
        h = new TokenMathHarness();
    }

    // ═══════════════════════════════════════════════════════════════
    //  NORMALIZE
    // ═══════════════════════════════════════════════════════════════

    function test_normalize_18dec() public view {
        assertEq(h.normalize(1e18, 18), 1e18);
    }

    function test_normalize_6dec() public view {
        assertEq(h.normalize(1e6, 6), 1e18);
    }

    function test_normalize_8dec() public view {
        assertEq(h.normalize(1e8, 8), 1e18);
    }

    function test_normalize_zeroAmount() public view {
        assertEq(h.normalize(0, 6), 0);
        assertEq(h.normalize(0, 18), 0);
        assertEq(h.normalize(0, 8), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  DENORMALIZE
    // ═══════════════════════════════════════════════════════════════

    function test_denormalize_18dec() public view {
        assertEq(h.denormalize(1e18, 18), 1e18);
    }

    function test_denormalize_6dec() public view {
        assertEq(h.denormalize(1e18, 6), 1e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //  toUSD
    // ═══════════════════════════════════════════════════════════════

    function test_toUSD_1weth_at_3000() public view {
        // 1 WETH at $3000 => 3000e18 USD
        uint256 result = h.toUSD(1e18, 3000e18, 18);
        assertEq(result, 3000e18);
    }

    function test_toUSD_1usdc_at_1dollar() public view {
        // 1 USDC at $1 => 1e18 USD
        uint256 result = h.toUSD(1e6, 1e18, 6);
        assertEq(result, 1e18);
    }

    function test_toUSD_3000usdc() public view {
        // 3000 USDC at $1 => 3000e18 USD
        uint256 result = h.toUSD(3000e6, 1e18, 6);
        assertEq(result, 3000e18);
    }

    function test_toUSD_zeroAmount() public view {
        assertEq(h.toUSD(0, 3000e18, 18), 0);
        assertEq(h.toUSD(0, 1e18, 6), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  fromUSD
    // ═══════════════════════════════════════════════════════════════

    function test_fromUSD_3000_to_weth() public view {
        // $3000 at ETH=$3000 => 1 WETH
        uint256 result = h.fromUSD(3000e18, 3000e18, 18);
        assertEq(result, 1e18);
    }

    function test_fromUSD_3000_to_usdc() public view {
        // $3000 at USDC=$1 => 3000 USDC
        uint256 result = h.fromUSD(3000e18, 1e18, 6);
        assertEq(result, 3000e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //  CROSS-CONVERSION
    // ═══════════════════════════════════════════════════════════════

    function test_crossConversion_1weth_to_usdc() public view {
        // 1 WETH at $3000 -> toUSD -> fromUSD to USDC at $1
        uint256 usdValue = h.toUSD(1e18, 3000e18, 18);
        uint256 usdcAmount = h.fromUSD(usdValue, 1e18, 6);
        assertEq(usdcAmount, 3000e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //  FUZZ: ROUND-TRIP
    // ═══════════════════════════════════════════════════════════════

    function testFuzz_roundTrip(uint256 amount, uint8 decimals) public view {
        // Bound decimals to a realistic range (0..18)
        decimals = uint8(bound(decimals, 0, 18));
        // Bound amount to avoid overflow in normalize (amount * 10^(18-dec))
        // Max safe: type(uint256).max / 10^18
        uint256 maxAmount = type(uint256).max / (10 ** 18);
        amount = bound(amount, 0, maxAmount);

        uint256 normalized = h.normalize(amount, decimals);
        uint256 recovered = h.denormalize(normalized, decimals);

        // Due to integer division in denormalize when dec < 18, recovered <= amount
        assertLe(recovered, amount);

        // The loss should be at most the precision gap (10^(18-dec) - 1)
        if (decimals < 18) {
            uint256 precisionUnit = 10 ** (18 - decimals);
            assertLe(amount - recovered, precisionUnit - 1);
        } else {
            assertEq(recovered, amount);
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  NORMALIZE — additional
    // ═══════════════════════════════════════════════════════════════

    function test_normalize_0dec() public view {
        // 1 unit of a 0-decimal token should become 1e18
        assertEq(h.normalize(1, 0), 1e18);
    }

    function test_normalize_dustAmount_6dec() public view {
        // 1 USDC-wei (smallest unit) should become 1e12
        assertEq(h.normalize(1, 6), 1e12);
    }

    // ═══════════════════════════════════════════════════════════════
    //  DENORMALIZE — additional
    // ═══════════════════════════════════════════════════════════════

    function test_denormalize_roundsDown() public view {
        // A sub-unit WAD value (e.g. 1e11 for 6-dec) should round down to 0
        // 1e11 / 1e12 = 0 in integer math
        assertEq(h.denormalize(1e11, 6), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  ROUND-TRIP — deterministic
    // ═══════════════════════════════════════════════════════════════

    function test_roundTrip_18dec() public view {
        uint256 x = 123456789e9; // arbitrary 18-dec amount
        assertEq(h.denormalize(h.normalize(x, 18), 18), x);
    }

    function test_roundTrip_6dec() public view {
        // Whole units: 500 USDC = 500e6 → normalize → denormalize = 500e6
        uint256 x = 500e6;
        assertEq(h.denormalize(h.normalize(x, 6), 6), x);
    }

    // ═══════════════════════════════════════════════════════════════
    //  toUSD — additional
    // ═══════════════════════════════════════════════════════════════

    function test_toUSD_halfWeth() public view {
        // 0.5 WETH at $3000 = 1500 USD
        uint256 result = h.toUSD(0.5e18, 3000e18, 18);
        assertEq(result, 1500e18);
    }

    function test_toUSD_zeroPrice() public view {
        // Any amount at price 0 => 0 USD (toUSD: amount * 0 / 1e18 = 0)
        assertEq(h.toUSD(1e18, 0, 18), 0);
        assertEq(h.toUSD(1000e6, 0, 6), 0);
    }

    function test_toUSD_8dec_token() public view {
        // 1e8 of an 8-dec token at $50000 = 50000 USD
        uint256 result = h.toUSD(1e8, 50000e18, 8);
        assertEq(result, 50000e18);
    }

    // ═══════════════════════════════════════════════════════════════
    //  fromUSD — additional
    // ═══════════════════════════════════════════════════════════════

    function test_fromUSD_dustValue() public view {
        // Very small USD value: $0.000001 (1e12 WAD) at $1 to 6-dec token
        // fromUSD: denormalize(1e12 * 1e18 / 1e18, 6) = denormalize(1e12, 6) = 1e12/1e12 = 1
        uint256 result = h.fromUSD(1e12, 1e18, 6);
        assertEq(result, 1); // 1 USDC-wei
    }

    function test_fromUSD_subDust() public view {
        // Below 1 wei: $0.0000001 (1e11 WAD) at $1 to 6-dec token
        // fromUSD: denormalize(1e11 * 1e18 / 1e18, 6) = denormalize(1e11, 6) = 0
        uint256 result = h.fromUSD(1e11, 1e18, 6);
        assertEq(result, 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  CROSS-CONVERSION — additional
    // ═══════════════════════════════════════════════════════════════

    function test_crossConversion_5000usdc_to_weth() public view {
        // 5000 USDC at $1 -> toUSD -> fromUSD to WETH at $2500
        uint256 usdValue = h.toUSD(5000e6, 1e18, 6);
        assertEq(usdValue, 5000e18);
        uint256 wethAmount = h.fromUSD(usdValue, 2500e18, 18);
        assertEq(wethAmount, 2e18); // 5000/2500 = 2 WETH
    }

    // ═══════════════════════════════════════════════════════════════
    //  FUZZ: fromUSD ↔ toUSD round-trip — bounded
    // ═══════════════════════════════════════════════════════════════

    function testFuzz_fromUSD_toUSD_bounded(uint256 amount, uint256 price, uint8 dec) public view {
        dec = uint8(bound(dec, 0, 18));
        price = bound(price, 1, 1e15); // 1 wei to $10M (8-dec)
        // Max amount to avoid overflow: amount * 10^(18-dec) * price / 1e18 < 2^256
        uint256 maxAmt = type(uint256).max / (10 ** (18 - dec)) / price;
        amount = bound(amount, 0, maxAmt);

        uint256 usd = h.toUSD(amount, price, dec);
        if (usd == 0) return; // skip trivial case

        uint256 recovered = h.fromUSD(usd, price, dec);
        // recovered <= amount due to integer division
        assertLe(recovered, amount, "recovered should not exceed original");
    }
}
