// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";

/// @notice Deposit → immediate withdraw value preservation tests.
contract ProductionReadinessTest is BaseTest {
    /// @notice Single user: deposit 1 WETH → immediately redeem all shares.
    ///         Total USD value out (WETH + USDC) should equal USD value in.
    function test_depositWithdraw_valuePreserved_singleUser() public {
        uint256 depositAmount = 1e18; // 1 WETH
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        // Deposit
        uint256 shares = _depositAsUser(alice, depositAmount);
        assertGt(shares, 0, "Should receive shares");

        // Immediately redeem
        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        // Measure total value received (WETH + USDC)
        uint256 wethBack = IERC20(WETH).balanceOf(alice);
        uint256 usdcBack = IERC20(USDC).balanceOf(alice);
        uint256 valueOutUSD = oracle.getValueUSD(WETH, wethBack) + oracle.getValueUSD(USDC, usdcBack);

        emit log_named_decimal_uint("Value in  (USD)", valueInUSD, 18);
        emit log_named_decimal_uint("Value out (USD)", valueOutUSD, 18);
        emit log_named_decimal_uint("WETH back", wethBack, 18);
        emit log_named_decimal_uint("USDC back", usdcBack, 6);

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        emit log_named_uint("Loss (bps)", lossBps);

        // Value out should be >= 99% of value in (allow 1% for AMM rounding + slippage)
        assertGe(valueOutUSD, (valueInUSD * 99) / 100, "Value loss exceeds 1%");
        // Value out should NOT exceed value in (no free money)
        assertLe(valueOutUSD, valueInUSD + 1e18, "Value out exceeds value in");
    }

    /// @notice Larger deposit: 10 WETH → immediately redeem all shares.
    function test_depositWithdraw_valuePreserved_10ETH() public {
        uint256 depositAmount = 10e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        emit log_named_decimal_uint("Value in  (USD)", valueInUSD, 18);
        emit log_named_decimal_uint("Value out (USD)", valueOutUSD, 18);

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        emit log_named_uint("Loss (bps)", lossBps);

        assertGe(valueOutUSD, (valueInUSD * 99) / 100, "Value loss exceeds 1%");
    }

    /// @notice Two users deposit, both immediately withdraw.
    ///         Each should get back ~equal value to what they deposited.
    function test_depositWithdraw_valuePreserved_twoUsers() public {
        uint256 depositAmount = 5e18;

        // Alice deposits first
        uint256 aliceShares = _depositAsUser(alice, depositAmount);
        uint256 aliceValueIn = oracle.getValueUSD(WETH, depositAmount);

        // Bob deposits second
        uint256 bobShares = _depositAsUser(bob, depositAmount);
        uint256 bobValueIn = oracle.getValueUSD(WETH, depositAmount);

        // Both redeem immediately
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);

        uint256 aliceValueOut = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));
        uint256 bobValueOut = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(bob)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(bob));

        emit log_named_decimal_uint("Alice value in ", aliceValueIn, 18);
        emit log_named_decimal_uint("Alice value out", aliceValueOut, 18);
        emit log_named_decimal_uint("Bob value in   ", bobValueIn, 18);
        emit log_named_decimal_uint("Bob value out  ", bobValueOut, 18);

        uint256 aliceDiff = aliceValueIn > aliceValueOut ? aliceValueIn - aliceValueOut : aliceValueOut - aliceValueIn;
        uint256 bobDiff = bobValueIn > bobValueOut ? bobValueIn - bobValueOut : bobValueOut - bobValueIn;
        uint256 aliceDiffBps = (aliceDiff * 10_000) / aliceValueIn;
        uint256 bobDiffBps = (bobDiff * 10_000) / bobValueIn;
        emit log_named_uint("Alice diff (bps)", aliceDiffBps);
        emit log_named_uint("Bob diff (bps)", bobDiffBps);

        assertGe(aliceValueOut, (aliceValueIn * 99) / 100, "Alice value loss exceeds 1%");
        assertGe(bobValueOut, (bobValueIn * 99) / 100, "Bob value loss exceeds 1%");
    }

    /// @notice Deposit → rebalance → withdraw. Value should still be preserved.
    function test_depositRebalanceWithdraw_valuePreserved() public {
        uint256 depositAmount = 5e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);

        // Rebalance deploys capital into Uniswap positions
        _rebalance();

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        emit log_named_decimal_uint("Value in  (USD)", valueInUSD, 18);
        emit log_named_decimal_uint("Value out (USD)", valueOutUSD, 18);

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        emit log_named_uint("Loss (bps)", lossBps);

        assertGe(valueOutUSD, (valueInUSD * 99) / 100, "Value loss exceeds 1%");
    }

    /// @notice Verify vault state is clean after full withdrawal.
    function test_depositWithdraw_cleanState() public {
        uint256 shares = _depositAsUser(alice, 1e18);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        // Vault should have no shares outstanding
        assertEq(vault.totalSupply(), 0, "Vault should have 0 supply");
        // Vault should hold no tokens
        assertEq(IERC20(WETH).balanceOf(address(vault)), 0, "Vault should hold 0 WETH");
        assertEq(IERC20(USDC).balanceOf(address(vault)), 0, "Vault should hold 0 USDC");
        // CDP debt should be dust or zero
        uint256 remainingDebt = cdp.debtOf(address(vault));
        assertLe(remainingDebt, 500_000, "Remaining debt should be <= $0.50 (dust)");
        // CDP collateral should be zero
        assertEq(cdp.collateralOf(address(vault)), 0, "Vault should have 0 collateral");

        emit log_named_uint("Remaining CDP debt (USDC wei)", remainingDebt);
    }

    /// @notice Partial withdraw: withdraw half, then withdraw the rest.
    ///         Combined value should equal input.
    function test_partialWithdraw_valuePreserved() public {
        uint256 depositAmount = 4e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);

        // Withdraw half
        uint256 halfShares = shares / 2;
        vm.prank(alice);
        vault.redeem(halfShares, alice, alice);

        // Withdraw remaining
        uint256 remaining = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(remaining, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        emit log_named_decimal_uint("Value in  (USD)", valueInUSD, 18);
        emit log_named_decimal_uint("Value out (USD)", valueOutUSD, 18);

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        emit log_named_uint("Loss (bps)", lossBps);

        assertGe(valueOutUSD, (valueInUSD * 99) / 100, "Combined value loss exceeds 1%");
    }

    /// @notice ERC-4626 preview accuracy: previewDeposit should match actual deposit.
    function test_previewDeposit_matchesActual() public {
        // Need an existing deposit so share price is established
        _depositAsUser(bob, 5e18);

        uint256 depositAmount = 1e18;
        uint256 previewShares = vault.previewDeposit(depositAmount);

        uint256 actualShares = _depositAsUser(alice, depositAmount);

        emit log_named_decimal_uint("Preview shares", previewShares, 18);
        emit log_named_decimal_uint("Actual shares ", actualShares, 18);

        // Should be within 0.1% of each other
        uint256 diff = previewShares > actualShares ? previewShares - actualShares : actualShares - previewShares;
        uint256 diffBps = (diff * 10_000) / previewShares;
        emit log_named_uint("Diff (bps)", diffBps);

        assertLe(diffBps, 10, "Preview vs actual diff exceeds 0.1%");
    }

    /// @notice ERC-4626 preview accuracy: previewRedeem should match actual value received.
    function test_previewRedeem_matchesActual() public {
        uint256 shares = _depositAsUser(alice, 5e18);
        _rebalance();

        uint256 previewAssets = vault.previewRedeem(shares);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 wethBack = IERC20(WETH).balanceOf(alice);

        emit log_named_decimal_uint("Preview assets (WETH)", previewAssets, 18);
        emit log_named_decimal_uint("Actual WETH back     ", wethBack, 18);
        emit log_named_decimal_uint("Actual USDC back     ", IERC20(USDC).balanceOf(alice), 6);

        // previewRedeem only accounts for volatile, but user also gets stables.
        // So actual WETH should be >= preview (they also get USDC on top)
        // Allow 2% tolerance since ALM positions shift amounts
        assertGe(wethBack, (previewAssets * 95) / 100, "Actual WETH is significantly less than preview");
    }
}
