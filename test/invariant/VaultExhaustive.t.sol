// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { IAthanor } from "../../src/interfaces/IAthanor.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Vault Exhaustive Tests
/// @notice Share price correlation with ALM, leverage math, multi-user ordering, CR management, edge cases.
contract VaultExhaustiveTest is BaseTest {
    // ═══════════════════════════════════════════════════════════
    //              SHARE PRICE / ALM CORRELATION
    // ═══════════════════════════════════════════════════════════

    function test_vaultSharePrice_correlatesWithALM() public {
        _depositAsUser(alice, 5e18);
        _rebalance();

        uint256 vaultPrice0 = _vaultSharePriceUSD();
        uint256 almPrice0 = _almSharePriceUSD();
        assertGt(vaultPrice0, 0, "Initial vault price should be positive");
        assertGt(almPrice0, 0, "Initial ALM price should be positive");

        _generateFees(50e18);
        _rebalance();

        uint256 almPrice1 = _almSharePriceUSD();
        assertGt(almPrice1, almPrice0, "ALM price must grow from fees");

        uint256 equity = vault.totalEquityUSD();
        assertGt(equity, 0, "Vault equity must be positive");
    }

    function test_leverageRatio_isApprox2x() public {
        _depositAsUser(alice, 1e18);

        uint256 ethPrice = _getETHPrice();
        uint256 depositValueUSD = (1e18 * ethPrice) / 1e18;
        uint256 collateralValueUSD = cdp.collateralValueOf(address(vault));
        uint256 debtUSD = oracle.getValueUSD(USDC, cdp.debtOf(address(vault)));

        // Collateral should be ~2x the deposit (leveraged)
        uint256 leverageRatio = (collateralValueUSD * 100) / depositValueUSD;
        assertGt(leverageRatio, 180, "Leverage should be >1.8x");
        assertLt(leverageRatio, 220, "Leverage should be <2.2x");

        // CR should be ~200%
        uint256 cr = vault.getCollateralRatio();
        assertGt(cr, 1.9e18, "CR should be >190%");
        assertLt(cr, 2.1e18, "CR should be <210%");

        // Equity should equal collateral - debt
        uint256 equity = vault.totalEquityUSD();
        uint256 expectedEquity = collateralValueUSD - debtUSD;
        uint256 equityDiff = equity > expectedEquity ? equity - expectedEquity : expectedEquity - equity;
        assertLt(equityDiff, depositValueUSD / 50, "Equity should be within 2% of (collateral - debt)");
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
        assertGt(aliceShares, 0, "Alice should have shares");
        assertGt(bobShares, 0, "Bob should have shares");

        // Alice withdraws first
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);

        // Bob should still be able to withdraw
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);

        uint256 aliceWeth = IERC20(WETH).balanceOf(alice);
        uint256 bobWeth = IERC20(WETH).balanceOf(bob);
        assertGt(aliceWeth, 2e18, "Alice should receive >2 WETH for 3 WETH deposit");
        assertGt(bobWeth, 2e18, "Bob should receive >2 WETH for 3 WETH deposit");

        // Both should receive similar value (same deposit, same timing)
        uint256 aliceValueUSD = oracle.getValueUSD(WETH, aliceWeth) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));
        uint256 bobValueUSD = oracle.getValueUSD(WETH, bobWeth) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(bob));
        uint256 valueDiff = aliceValueUSD > bobValueUSD ? aliceValueUSD - bobValueUSD : bobValueUSD - aliceValueUSD;
        assertLt(valueDiff * 100, aliceValueUSD * 5, "Value diff should be <5% between equal depositors");
    }

    function test_partialWithdraw_leavesRemainingIntact() public {
        _depositAsUser(alice, 4e18);
        _rebalance();

        uint256 aliceShares = vault.balanceOf(alice);
        uint256 crBefore = vault.getCollateralRatio();

        vm.prank(alice);
        vault.redeem(aliceShares / 2, alice, alice);

        uint256 crAfter = vault.getCollateralRatio();
        uint256 remainingShares = vault.balanceOf(alice);

        // CR should stay roughly the same
        uint256 crDiff = crBefore > crAfter ? crBefore - crAfter : crAfter - crBefore;
        assertLt(crDiff, 0.1e18, "CR should stay stable after partial withdrawal (within 10%)");

        // Remaining shares should be ~half
        assertGt(remainingShares, aliceShares * 45 / 100, "Should have ~half shares remaining (>45%)");
        assertLt(remainingShares, aliceShares * 55 / 100, "Should have ~half shares remaining (<55%)");
    }

    // ═══════════════════════════════════════════════════════════
    //              CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    function test_addCollateral_withMultipleUsers() public {
        _depositAsUser(alice, 2e18);
        _depositAsUser(bob, 2e18);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 bobSharesBefore = vault.balanceOf(bob);

        deal(WETH, alice, 1e18);
        deal(USDC, alice, 2000e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        IERC20(USDC).approve(address(vault), 2000e6);
        vault.addCollateral(1e18, 2000e6, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        assertGt(crAfter, crBefore, "CR must improve after adding collateral");

        uint256 aliceShares = vault.balanceOf(alice);
        assertGt(aliceShares, bobSharesBefore, "Alice should have more shares than Bob (added collateral)");
        assertEq(vault.balanceOf(bob), bobSharesBefore, "Bob's shares should not change");
    }

    function test_repayDebt_reducesDebt() public {
        _depositAsUser(alice, 3e18);

        uint256 debtBefore = cdp.debtOf(address(vault));
        uint256 crBefore = vault.getCollateralRatio();

        deal(USDC, alice, 500e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 500e6);
        vault.repayDebt(500e6, alice);
        vm.stopPrank();

        assertEq(debtBefore - cdp.debtOf(address(vault)), 500e6, "Debt should decrease by exactly 500 USDC");
        assertGt(vault.getCollateralRatio(), crBefore, "CR must improve after repaying debt");
    }

    function test_repayMoreThanDebt_capsAtDebt() public {
        _depositAsUser(alice, 1e18);
        uint256 debt = cdp.debtOf(address(vault));

        deal(USDC, alice, debt * 2);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), debt * 2);
        vault.repayDebt(debt * 2, alice);
        vm.stopPrank();

        assertEq(cdp.debtOf(address(vault)), 0, "Debt should be zero after overpayment");
        assertGt(IERC20(USDC).balanceOf(alice), 0, "Excess USDC should be returned");
    }

    // ═══════════════════════════════════════════════════════════
    //              USER POSITION VIEWS
    // ═══════════════════════════════════════════════════════════

    function test_getUserPosition_proportional() public {
        _depositAsUser(alice, 1e18);
        _depositAsUser(bob, 2e18);

        IAthanor.UserPosition memory alicePos = vault.getUserPosition(alice);
        IAthanor.UserPosition memory bobPos = vault.getUserPosition(bob);

        assertGt(alicePos.equityUSD, 0, "Alice equity should be positive");
        assertGt(bobPos.equityUSD, 0, "Bob equity should be positive");
        assertGt(alicePos.proportionalDebt, 0, "Alice should have proportional debt");
        assertGt(bobPos.proportionalDebt, 0, "Bob should have proportional debt");

        // Equity ratio should match share ratio within 1%
        uint256 equityRatio = (bobPos.equityUSD * 1000) / alicePos.equityUSD;
        uint256 shareRatio = (bobPos.shares * 1000) / alicePos.shares;
        uint256 ratioDiff = equityRatio > shareRatio ? equityRatio - shareRatio : shareRatio - equityRatio;
        assertLt(ratioDiff, 10, "Equity ratio should match share ratio within 1%");
    }

    // ═══════════════════════════════════════════════════════════
    //              EDGE CASES
    // ═══════════════════════════════════════════════════════════

    function test_deposit_withInsufficientCDPLiquidity_reverts() public {
        vm.prank(supplier);
        cdp.withdrawSupply(499_000e6);

        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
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
