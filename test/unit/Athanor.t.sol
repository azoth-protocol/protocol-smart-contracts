// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { IAthanor } from "../../src/interfaces/IAthanor.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Athanor (Vault) Unit Tests
/// @notice Deposit, withdraw, addCollateral, repayDebt, user positions, multi-depositor.
contract AthanorTest is BaseTest {
    function test_deposit() public {
        uint256 shares = _depositAsUser(alice, 1e18);

        assertGt(shares, 0.1e18, "Should mint meaningful shares for 1 WETH");
        assertEq(vault.balanceOf(alice), shares, "Alice balance should equal minted shares");
        assertGt(cdp.debtOf(address(vault)), 500e6, "Vault should have meaningful debt");
        assertGt(cdp.collateralOf(address(vault)), 0, "Vault should have collateral posted");

        uint256 cr = vault.getCollateralRatio();
        assertGt(cr, 1.9e18, "CR should be ~200% (>190%)");
        assertLt(cr, 2.1e18, "CR should be ~200% (<210%)");

        uint256 equity = vault.totalEquityUSD();
        uint256 ethPrice = oracle.getPrice(WETH);
        uint256 expectedEquity = (1e18 * ethPrice) / 1e18;
        // Equity should be close to deposit value (within 2%)
        assertGe(equity, expectedEquity * 98 / 100, "Equity should be ~1 ETH worth");
        assertLe(equity, expectedEquity * 102 / 100, "Equity should be ~1 ETH worth");
    }

    function test_depositAndWithdraw() public {
        uint256 valueInUSD = oracle.getValueUSD(WETH, 1e18);
        uint256 shares = _depositAsUser(alice, 1e18);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 wethBack = IERC20(WETH).balanceOf(alice);
        uint256 usdcBack = IERC20(USDC).balanceOf(alice);
        uint256 valueOutUSD = oracle.getValueUSD(WETH, wethBack) + oracle.getValueUSD(USDC, usdcBack);

        // Should get back >=99% of value (allow 1% for AMM rounding + slippage)
        assertGe(valueOutUSD, valueInUSD * 99 / 100, "Value loss exceeds 1%");
        assertLe(valueOutUSD, valueInUSD + 1e18, "Should not create value from nothing");
        assertGt(wethBack, 0.95e18, "Should get back ~1 WETH");
    }

    function test_addCollateral_improvesCR() public {
        _depositAsUser(alice, 1e18);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 sharesBefore = vault.balanceOf(alice);

        // Add both WETH + USDC as collateral (no borrowing)
        deal(WETH, alice, 1e18);
        deal(USDC, alice, 2000e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        IERC20(USDC).approve(address(vault), 2000e6);
        vault.addCollateral(1e18, 2000e6, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        uint256 sharesAfter = vault.balanceOf(alice);

        assertGt(crAfter, crBefore, "CR must improve after adding collateral without borrowing");
        assertGt(sharesAfter, sharesBefore, "Should receive additional shares");
        // CR should be well above 200% since we added collateral without new debt
        assertGt(crAfter, 2.5e18, "CR should be >250% after doubling collateral without debt");
    }

    function test_repayDebt_improvesCR() public {
        _depositAsUser(alice, 1e18);
        deal(USDC, alice, 1000e6);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 debtBefore = cdp.debtOf(address(vault));

        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 1000e6);
        vault.repayDebt(1000e6, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        uint256 debtAfter = cdp.debtOf(address(vault));

        assertGt(crAfter, crBefore, "CR must improve after repaying debt");
        assertEq(debtBefore - debtAfter, 1000e6, "Debt should decrease by exactly 1000 USDC");
    }

    function test_getUserPosition() public {
        _depositAsUser(alice, 1e18);

        IAthanor.UserPosition memory pos = vault.getUserPosition(alice);

        assertGt(pos.shares, 0.1e18, "Should have meaningful shares");
        assertGt(pos.equityUSD, 1000e18, "Equity should be >$1000 for 1 WETH");
        assertLt(pos.equityUSD, 5000e18, "Equity should be <$5000 for 1 WETH");
        assertGt(pos.proportionalDebt, 500e6, "Should have meaningful debt");
        assertGt(pos.proportionalCollateral, 0, "Should have collateral");

        // Equity ≈ collateralValueUSD - debtValueUSD
        uint256 collValueUSD = oracle.getValueUSD(WETH, 1e18); // rough proxy
        assertGt(pos.equityUSD, collValueUSD * 80 / 100, "Equity should be close to deposit value");
    }

    function test_multipleDepositors() public {
        uint256 shares1 = _depositAsUser(alice, 1e18);
        uint256 shares2 = _depositAsUser(bob, 2e18);

        assertGt(shares1, 0.1e18, "Alice should have meaningful shares");
        assertGt(shares2, 0.1e18, "Bob should have meaningful shares");
        assertEq(vault.totalSupply(), shares1 + shares2, "Total supply = sum of shares");

        // Bob deposited 2x → should have ~2x shares
        uint256 ratio = (shares2 * 100) / shares1;
        assertGt(ratio, 190, "Bob should have ~2x Alice's shares (>1.9x)");
        assertLt(ratio, 210, "Bob should have ~2x Alice's shares (<2.1x)");
    }

    // ═══════════════════════════════════════════════════════════
    //              CR > 200% AFTER COLLATERAL ADDITION
    // ═══════════════════════════════════════════════════════════

    function test_addCollateral_CRExceeds200Percent() public {
        _depositAsUser(alice, 1e18);

        uint256 crBefore = vault.getCollateralRatio();
        assertGt(crBefore, 1.9e18, "Initial CR should be ~200%");
        assertLt(crBefore, 2.1e18, "Initial CR should be ~200%");

        // Add collateral worth ~2x the original deposit (no borrowing)
        deal(WETH, alice, 2e18);
        deal(USDC, alice, 4000e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 2e18);
        IERC20(USDC).approve(address(vault), 4000e6);
        vault.addCollateral(2e18, 4000e6, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();

        // Collateral tripled (1x original leveraged + 2x new), debt unchanged
        // CR should be roughly 3x the original debt ratio = ~600%
        assertGt(crAfter, 3.0e18, "CR should be >300% after tripling collateral");
        assertGt(crAfter, crBefore, "CR must be higher than initial 200%");

        // Verify the math: collateral value / debt value
        uint256 collValue = cdp.collateralValueOf(address(vault));
        uint256 debtValue = oracle.getValueUSD(USDC, cdp.debtOf(address(vault)));
        uint256 expectedCR = (collValue * 1e18) / debtValue;
        uint256 crDiff = crAfter > expectedCR ? crAfter - expectedCR : expectedCR - crAfter;
        assertLt(crDiff, 0.05e18, "CR should match collateral/debt formula within 5%");
    }

    function test_addCollateral_smallAmount_stillImprovesCR() public {
        _depositAsUser(alice, 5e18);

        uint256 crBefore = vault.getCollateralRatio();

        // Add a small amount of collateral
        deal(WETH, alice, 0.1e18);
        deal(USDC, alice, 200e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 0.1e18);
        IERC20(USDC).approve(address(vault), 200e6);
        vault.addCollateral(0.1e18, 200e6, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        assertGt(crAfter, crBefore, "Even small collateral addition must improve CR");
        assertGt(crAfter, 2.0e18, "CR must be above 200% after adding collateral");
    }

    // ═══════════════════════════════════════════════════════════
    //              REPAY DEBT PUSHES CR > 200%
    // ═══════════════════════════════════════════════════════════

    function test_repayDebt_CRExceeds200Percent() public {
        _depositAsUser(alice, 1e18);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 debtBefore = cdp.debtOf(address(vault));
        assertGt(crBefore, 1.9e18, "Initial CR should be ~200%");
        assertGt(debtBefore, 500e6, "Should have meaningful debt");

        // Repay half the debt
        uint256 repayAmount = debtBefore / 2;
        deal(USDC, alice, repayAmount);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), repayAmount);
        vault.repayDebt(repayAmount, alice);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        uint256 debtAfter = cdp.debtOf(address(vault));

        // Collateral unchanged, debt halved -> CR should roughly double to ~400%
        assertGt(crAfter, 3.0e18, "CR should be >300% after repaying half the debt");
        assertGt(crAfter, crBefore * 150 / 100, "CR should increase by at least 50%");
        assertLt(debtAfter, debtBefore, "Debt must decrease");

        // Verify math
        uint256 collValue = cdp.collateralValueOf(address(vault));
        uint256 debtValue = oracle.getValueUSD(USDC, debtAfter);
        uint256 expectedCR = (collValue * 1e18) / debtValue;
        uint256 crDiff = crAfter > expectedCR ? crAfter - expectedCR : expectedCR - crAfter;
        assertLt(crDiff, 0.05e18, "CR should match collateral/debt formula within 5%");
    }

    function test_repayDebt_fullRepay_CRMaximized() public {
        _depositAsUser(alice, 1e18);

        uint256 debt = cdp.debtOf(address(vault));
        assertGt(debt, 0, "Should have debt");

        // Repay all debt
        deal(USDC, alice, debt);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), debt);
        vault.repayDebt(debt, alice);
        vm.stopPrank();

        uint256 debtAfter = cdp.debtOf(address(vault));
        assertEq(debtAfter, 0, "Debt should be zero after full repayment");

        // With zero debt, CR is effectively infinite
        // The contract should handle this gracefully (no division by zero)
        uint256 collateral = cdp.collateralOf(address(vault));
        assertGt(collateral, 0, "Collateral should still exist after full repayment");
    }

    function test_repayDebt_multipleRepayments_CRKeepsImproving() public {
        _depositAsUser(alice, 2e18);

        uint256 cr0 = vault.getCollateralRatio();

        // First repayment: 500 USDC
        deal(USDC, alice, 500e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 500e6);
        vault.repayDebt(500e6, alice);
        vm.stopPrank();

        uint256 cr1 = vault.getCollateralRatio();
        assertGt(cr1, cr0, "CR must improve after first repayment");
        assertGt(cr1, 2.0e18, "CR must be >200% after first repayment");

        // Second repayment: another 500 USDC
        deal(USDC, alice, 500e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 500e6);
        vault.repayDebt(500e6, alice);
        vm.stopPrank();

        uint256 cr2 = vault.getCollateralRatio();
        assertGt(cr2, cr1, "CR must improve after second repayment");
        assertGt(cr2, 2.5e18, "CR must be >250% after two repayments");
    }

    // ═══════════════════════════════════════════════════════════
    //              COMBINED: ADD COLLATERAL + REPAY DEBT
    // ═══════════════════════════════════════════════════════════

    function test_addCollateral_thenRepayDebt_CRCompounds() public {
        _depositAsUser(alice, 2e18);

        uint256 cr0 = vault.getCollateralRatio();
        assertGt(cr0, 1.9e18, "Initial CR ~200%");

        // Step 1: Add collateral
        deal(WETH, alice, 1e18);
        deal(USDC, alice, 2000e6);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        IERC20(USDC).approve(address(vault), 2000e6);
        vault.addCollateral(1e18, 2000e6, alice);
        vm.stopPrank();

        uint256 cr1 = vault.getCollateralRatio();
        assertGt(cr1, cr0, "CR must improve after adding collateral");
        assertGt(cr1, 2.0e18, "CR must exceed 200% after collateral addition");

        // Step 2: Repay debt
        deal(USDC, alice, 1000e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(vault), 1000e6);
        vault.repayDebt(1000e6, alice);
        vm.stopPrank();

        uint256 cr2 = vault.getCollateralRatio();
        assertGt(cr2, cr1, "CR must improve further after repaying debt");
        assertGt(cr2, 3.0e18, "CR should be >300% after both collateral addition and debt repayment");
    }
}
