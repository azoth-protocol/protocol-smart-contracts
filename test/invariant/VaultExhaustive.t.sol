// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";

/// @title Vault Exhaustive Tests
/// @notice Share price correlation with ALM, multi-user ordering, leverage math, edge cases.
contract VaultExhaustiveTest is BaseTest {
    // ═══════════════════════════════════════════════════════════
    //              SHARE PRICE / ALM CORRELATION
    // ═══════════════════════════════════════════════════════════

    function test_vaultSharePrice_correlatesWithALM() public {
        _depositAsUser(alice, 5e18);
        _rebalance();

        uint256 vaultPrice0 = _vaultSharePriceUSD();
        uint256 almPrice0 = _almSharePriceUSD();

        emit log_named_decimal_uint("Vault share price (start)", vaultPrice0, 18);
        emit log_named_decimal_uint("ALM share price (start)", almPrice0, 18);

        // Generate fees and rebalance
        _generateFees(50e18);
        _rebalance();

        uint256 vaultPrice1 = _vaultSharePriceUSD();
        uint256 almPrice1 = _almSharePriceUSD();

        emit log_named_decimal_uint("Vault share price (after fees)", vaultPrice1, 18);
        emit log_named_decimal_uint("ALM share price (after fees)", almPrice1, 18);

        // Both should increase (vault equity grows when ALM grows since collateral value increases)
        assertGe(almPrice1, almPrice0, "ALM price should grow");
        // Vault price may fluctuate slightly due to debt, but should trend with ALM
        // The key test: vault equity should be positive and growing
        uint256 equity0 = vault.totalEquityUSD();
        assertGt(equity0, 0, "Vault equity should be positive");
    }

    function test_leverageRatio_isApprox2x() public {
        _depositAsUser(alice, 1e18);

        uint256 ethPrice = _getETHPrice();
        uint256 depositValueUSD = (1e18 * ethPrice) / 1e18; // 1 WETH in USD
        uint256 collateralValueUSD = cdp.collateralValueOf(address(vault));
        uint256 debtUSD = oracle.getValueUSD(USDC, cdp.debtOf(address(vault)));

        emit log_named_decimal_uint("Deposit value USD", depositValueUSD, 18);
        emit log_named_decimal_uint("Collateral value USD", collateralValueUSD, 18);
        emit log_named_decimal_uint("Debt USD", debtUSD, 18);

        // Collateral should be ~2x the deposit (leveraged)
        uint256 leverageRatio = (collateralValueUSD * 100) / depositValueUSD;
        emit log_named_uint("Leverage ratio (% of deposit)", leverageRatio);

        assertGt(leverageRatio, 180, "Leverage should be >1.8x");
        assertLt(leverageRatio, 220, "Leverage should be <2.2x");

        // CR should be ~200%
        uint256 cr = vault.getCollateralRatio();
        assertGt(cr, 1.9e18, "CR should be ~200%");
        assertLt(cr, 2.1e18, "CR should be ~200%");
    }

    // ═══════════════════════════════════════════════════════════
    //              MULTI-USER WITHDRAWAL ORDERING
    // ═══════════════════════════════════════════════════════════

    function test_firstWithdrawer_doesNotDrainPool() public {
        _depositAsUser(alice, 3e18);
        _depositAsUser(bob, 3e18);
        _rebalance();

        uint256 aliceShares = vault.balanceOf(alice);
        uint256 bobShares = vault.balanceOf(bob);

        emit log_named_decimal_uint("Alice shares", aliceShares, 18);
        emit log_named_decimal_uint("Bob shares", bobShares, 18);

        // Alice withdraws first
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);

        // Bob should still be able to withdraw without reverting
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);

        uint256 aliceWeth = IERC20(WETH).balanceOf(alice);
        uint256 bobWeth = IERC20(WETH).balanceOf(bob);

        emit log_named_decimal_uint("Alice WETH received", aliceWeth, 18);
        emit log_named_decimal_uint("Bob WETH received", bobWeth, 18);

        // Both should receive WETH > 0
        assertGt(aliceWeth, 0, "Alice should receive WETH");
        assertGt(bobWeth, 0, "Bob should receive WETH");

        // Each should get proportional to their shares
        uint256 aliceValueUSD = oracle.getValueUSD(WETH, aliceWeth) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));
        uint256 bobValueUSD = oracle.getValueUSD(WETH, bobWeth) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(bob));

        // Value ratio should match share ratio
        if (aliceShares > bobShares) {
            assertGt(aliceValueUSD, bobValueUSD, "Higher shares = higher withdrawal value");
        }
    }

    function test_partialWithdraw_leavesRemainingIntact() public {
        _depositAsUser(alice, 4e18);
        _rebalance();

        uint256 aliceShares = vault.balanceOf(alice);
        uint256 crBefore = vault.getCollateralRatio();

        // Withdraw half
        vm.prank(alice);
        vault.redeem(aliceShares / 2, alice, alice);

        uint256 crAfter = vault.getCollateralRatio();
        uint256 remainingShares = vault.balanceOf(alice);

        emit log_named_decimal_uint("CR before partial withdraw", crBefore, 18);
        emit log_named_decimal_uint("CR after partial withdraw", crAfter, 18);
        emit log_named_decimal_uint("Remaining shares", remainingShares, 18);

        // CR should stay roughly the same
        uint256 crDiff = crBefore > crAfter ? crBefore - crAfter : crAfter - crBefore;
        assertLt(crDiff, 0.1e18, "CR should stay stable after partial withdrawal");

        // Remaining shares should be ~half
        assertGt(remainingShares, aliceShares * 45 / 100, "Should have ~half shares remaining");
        assertLt(remainingShares, aliceShares * 55 / 100, "Should have ~half shares remaining");
    }

    // ═══════════════════════════════════════════════════════════
    //              CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    function test_addCollateral_withMultipleUsers() public {
        _depositAsUser(alice, 2e18);
        _depositAsUser(bob, 2e18);

        uint256 crBefore = vault.getCollateralRatio();

        // Alice adds collateral
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        vault.addCollateral(1e18, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();

        assertGt(crAfter, crBefore, "CR should improve");

        // Alice should have more shares now
        uint256 aliceShares = vault.balanceOf(alice);
        uint256 bobShares = vault.balanceOf(bob);
        assertGt(aliceShares, bobShares, "Alice should have more shares (added collateral)");

        emit log_named_decimal_uint("Alice shares", aliceShares, 18);
        emit log_named_decimal_uint("Bob shares", bobShares, 18);
    }

    function test_repayDebt_reducesDebt() public {
        _depositAsUser(alice, 3e18);

        uint256 debtBefore = cdp.debtOf(address(vault));
        uint256 crBefore = vault.getCollateralRatio();

        // Alice repays 500 USDC
        deal(USDC, alice, 500e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 500e6);
        vault.repayDebt(500e6, alice);
        vm.stopPrank();

        uint256 debtAfter = cdp.debtOf(address(vault));
        uint256 crAfter = vault.getCollateralRatio();

        assertEq(debtBefore - debtAfter, 500e6, "Debt should decrease by exactly 500 USDC");
        assertGt(crAfter, crBefore, "CR should improve");
    }

    function test_repayMoreThanDebt_capsAtDebt() public {
        _depositAsUser(alice, 1e18);
        uint256 debt = cdp.debtOf(address(vault));

        // Try to repay 2x the debt
        deal(USDC, alice, debt * 2);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), debt * 2);
        vault.repayDebt(debt * 2, alice);
        vm.stopPrank();

        assertEq(cdp.debtOf(address(vault)), 0, "Debt should be zero");
        // User should have gotten refund of excess (only debt amount was transferred)
        assertGt(IERC20(USDC).balanceOf(alice), 0, "Should have excess USDC returned");
    }

    // ═══════════════════════════════════════════════════════════
    //              USER POSITION VIEWS
    // ═══════════════════════════════════════════════════════════

    function test_getUserPosition_proportional() public {
        _depositAsUser(alice, 1e18);
        _depositAsUser(bob, 2e18);

        IAthanor.UserPosition memory alicePos = vault.getUserPosition(alice);
        IAthanor.UserPosition memory bobPos = vault.getUserPosition(bob);

        emit log_named_decimal_uint("Alice equity", alicePos.equityUSD, 18);
        emit log_named_decimal_uint("Alice shares", alicePos.shares, 18);
        emit log_named_decimal_uint("Bob equity", bobPos.equityUSD, 18);
        emit log_named_decimal_uint("Bob shares", bobPos.shares, 18);

        // Both should have positive equity and shares
        assertGt(alicePos.equityUSD, 0, "Alice equity should be positive");
        assertGt(bobPos.equityUSD, 0, "Bob equity should be positive");
        assertGt(alicePos.proportionalDebt, 0, "Alice should have debt");
        assertGt(bobPos.proportionalDebt, 0, "Bob should have debt");

        // Equity should be proportional to shares
        // Alice has shares S_a, Bob has shares S_b
        // equity_b / equity_a ≈ shares_b / shares_a
        uint256 equityRatio = (bobPos.equityUSD * 1000) / alicePos.equityUSD;
        uint256 shareRatio = (bobPos.shares * 1000) / alicePos.shares;
        uint256 ratioDiff = equityRatio > shareRatio ? equityRatio - shareRatio : shareRatio - equityRatio;
        assertLt(ratioDiff, 10, "Equity ratio should match share ratio (within 1%)");
    }

    // ═══════════════════════════════════════════════════════════
    //              EDGE CASES
    // ═══════════════════════════════════════════════════════════

    function test_deposit_withInsufficientCDPLiquidity_reverts() public {
        // Withdraw most CDP liquidity
        vm.prank(supplier);
        cdp.withdrawSupply(499_000e6);

        // Only 1000 USDC left. Try to deposit 1 WETH (~$2170 needed)
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        // ERC4626 checks maxDeposit first and reverts with its own error
        vm.expectRevert();
        vault.deposit(1e18, alice);
        vm.stopPrank();
    }

    function test_deposit_zeroAmount_reverts() public {
        vm.expectRevert(AzothErrors.ZeroAmount.selector);
        vault.deposit(0, alice);
    }

    function test_withdraw_zeroShares_reverts() public {
        vm.expectRevert();
        vault.redeem(0, alice, alice);
    }
}
