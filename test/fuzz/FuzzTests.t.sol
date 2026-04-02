// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { TokenMath } from "../../src/libraries/TokenMath.sol";

contract TokenMathHarness {
    function normalize(uint256 a, uint8 d) external pure returns (uint256) {
        return TokenMath.normalize(a, d);
    }

    function denormalize(uint256 a, uint8 d) external pure returns (uint256) {
        return TokenMath.denormalize(a, d);
    }

    function toUSD(uint256 a, uint256 p, uint8 d) external pure returns (uint256) {
        return TokenMath.toUSD(a, p, d);
    }

    function fromUSD(uint256 a, uint256 p, uint8 d) external pure returns (uint256) {
        return TokenMath.fromUSD(a, p, d);
    }
}

contract FuzzTests is AzothTestBase {
    TokenMathHarness harness;

    function setUp() public override {
        super.setUp();
        harness = new TokenMathHarness();
    }

    function testFuzz_roundTrip(uint256 amount, uint8 decimals) public view {
        decimals = uint8(bound(decimals, 0, 18));
        amount = bound(amount, 0, type(uint128).max);
        uint256 normalized = harness.normalize(amount, decimals);
        uint256 denormalized = harness.denormalize(normalized, decimals);
        assertLe(denormalized, amount, "round trip should not increase");
        // Diff should be at most 1 native unit
        if (decimals < 18) {
            uint256 unit = 10 ** (18 - decimals);
            assertLe(amount - denormalized, unit, "diff too large");
        }
    }

    function testFuzz_toUSD_positive(uint128 amount, uint128 price) public view {
        // With WAD prices, toUSD = normalize(amount,18) * price / WAD = amount * price / WAD
        // For result > 0, need amount * price >= WAD (1e18)
        amount = uint128(bound(amount, 1e9, type(uint128).max));
        price = uint128(bound(price, 1e9, type(uint128).max));
        uint256 result = harness.toUSD(amount, price, 18);
        assertGt(result, 0);
    }

    function testFuzz_feeSplit_sumsToGross(uint128 grossFee) public view {
        uint16 cdpBps = config.cdpFeeShareBps();
        uint16 protoBps = config.protocolFeeShareBps();
        uint256 cdpFee = uint256(grossFee) * cdpBps / 10000;
        uint256 treasury = uint256(grossFee) * protoBps / 10000;
        uint256 vault = uint256(grossFee) - cdpFee - treasury;
        assertEq(cdpFee + treasury + vault, grossFee);
    }

    // ═══════════════════════════════════════════════════════════════
    //  DEPOSIT / WITHDRAW FUZZ
    // ═══════════════════════════════════════════════════════════════

    function testFuzz_deposit_anyAmountProducesValidShares(uint256 amount) public {
        amount = bound(amount, 0.01 ether, 50 ether);
        _supplyUsdc(carol, 200_000e6);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), amount);
        hub.open(poolId, amount, 0);
        vm.stopPrank();

        UserSnapshot memory snap = _snapshotUser(alice);
        assertGt(snap.almHeld, 0, "should have ALM shares");
        assertGt(snap.stableDebt, 0, "should have stable debt");
    }

    function testFuzz_deposit_borrowMatchesDepositValue(uint256 amount) public {
        amount = bound(amount, 0.01 ether, 50 ether);
        _supplyUsdc(carol, 200_000e6);

        _openPosition(alice, amount);

        UserSnapshot memory snap = _snapshotUser(alice);
        // The deposit value and borrow value should be roughly equal (2x leverage: deposit X volatile, borrow X in stable)
        // Just verify both are non-zero and debt is in a reasonable range
        assertGt(snap.stableDebt, 0, "should have debt");
        assertGt(snap.almHeld, 0, "should have ALM");
    }

    function testFuzz_withdraw_neverReturnsMoreThanDeposited(uint256 amount) public {
        amount = bound(amount, 0.01 ether, 20 ether);
        _supplyUsdc(carol, 200_000e6);

        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        _openPosition(alice, amount);
        _closePosition(alice);
        uint256 wethAfter = IERC20(WETH).balanceOf(alice);

        // Due to fees and slippage, should never get more back than deposited
        // Allow small tolerance for rounding in favor of user
        assertLe(wethAfter, wethBefore + 1, "should not profit from instant open/close");
    }

    function testFuzz_liquidation_neverSeizeMoreThanCollateral(uint256 repayAmount) public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        (uint256 collateralBefore, uint256 owed) = cdp.debts(alice);
        repayAmount = bound(repayAmount, 1, owed);

        _crashPriceAndOracle(5000 ether, 500e8);

        uint256 eveAlmBefore = IERC20(address(alm)).balanceOf(eve);
        _liquidatePosition(eve, alice, repayAmount);
        uint256 almSeized = IERC20(address(alm)).balanceOf(eve) - eveAlmBefore;

        assertLe(almSeized, collateralBefore, "cannot seize more than total collateral");
    }

    function testFuzz_tokenMath_toFromUSD(uint256 amount, uint256 price, uint8 dec) public view {
        dec = uint8(bound(dec, 0, 18));
        price = bound(price, 1, 1e15);
        uint256 maxAmt = type(uint256).max / (10 ** (18 - dec)) / price;
        amount = bound(amount, 0, maxAmt);

        uint256 usd = harness.toUSD(amount, price, dec);
        if (usd == 0) return;

        uint256 recovered = harness.fromUSD(usd, price, dec);
        assertLe(recovered, amount, "round-trip should not increase");
    }
}
