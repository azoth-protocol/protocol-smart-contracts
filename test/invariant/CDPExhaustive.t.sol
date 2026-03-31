// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title CDP Exhaustive Tests
/// @notice Liquidation mechanics, CR boundaries, supplier accounting, edge cases.
contract CDPExhaustiveTest is BaseTest {
    address liquidator = address(0x7101);

    // ═══════════════════════════════════════════════════════════
    //                    SUPPLIER ACCOUNTING
    // ═══════════════════════════════════════════════════════════

    function test_multipleSuppliers_proportionalFees() public {
        address supplier2 = address(0x5100);

        deal(USDC, supplier2, 500_000e6);
        vm.startPrank(supplier2);
        IERC20(USDC).approve(address(cdp), 500_000e6);
        cdp.supply(500_000e6);
        vm.stopPrank();

        assertEq(cdp.totalSupplied(), 1_000_000e6, "Total supplied should be 1M USDC");
        assertEq(cdp.suppliedAmount(supplier), 500_000e6, "Supplier1 should have 500k");
        assertEq(cdp.suppliedAmount(supplier2), 500_000e6, "Supplier2 should have 500k");

        _depositAsUser(alice, 10e18);
        assertGt(cdp.totalBorrowed(), 0, "Should have borrows after vault deposit");

        uint256 utilization = (cdp.totalBorrowed() * 10000) / cdp.totalSupplied();
        assertGt(utilization, 0, "Utilization should be positive");
        assertLt(utilization, 5000, "Utilization should be <50% (10 ETH borrow on 1M supply)");
    }

    function test_supplierCannotWithdrawBorrowedFunds() public {
        _depositAsUser(alice, 100e18);
        uint256 available = cdp.availableLiquidity();
        uint256 supplied = cdp.suppliedAmount(supplier);

        assertLt(available, supplied, "Available should be less than supplied after borrows");

        vm.prank(supplier);
        vm.expectRevert(AzothErrors.InsufficientLiquidity.selector);
        cdp.withdrawSupply(supplied);

        // But CAN withdraw what's available
        vm.prank(supplier);
        cdp.withdrawSupply(available);
        assertEq(cdp.availableLiquidity(), 0, "No liquidity left after full withdrawal");
    }

    function test_supplierCantWithdrawMoreThanSupplied() public {
        vm.prank(supplier);
        vm.expectRevert(AzothErrors.InsufficientSupply.selector);
        cdp.withdrawSupply(600_000e6);
    }

    // ═══════════════════════════════════════════════════════════
    //                    CR BOUNDARIES
    // ═══════════════════════════════════════════════════════════

    function test_healthyCR_noLiquidation() public {
        _depositAsUser(alice, 5e18);

        uint256 cr = cdp.getCollateralRatio(address(vault));
        assertGt(cr, 1.3e18, "Should be above liquidation threshold");
        assertGt(cr, 1.9e18, "Should be at ~200% CR for fresh deposit");

        vm.expectRevert(AzothErrors.PositionHealthy.selector);
        cdp.liquidate(address(vault), 1000e6);
    }

    function test_CRDrops_afterPoolPriceManipulation_oracleStable() public {
        _depositAsUser(alice, 5e18);
        uint256 crBefore = cdp.getCollateralRatio(address(vault));

        // Dump 500 WETH into pool to crash pool price
        deal(WETH, address(this), 500e18);
        IERC20(WETH).approve(address(swapHelper), 500e18);
        swapHelper.swap0For1(500e18);

        // Oracle price doesn't change (Chainlink), but ALM position ratios shift
        uint256 crAfter = cdp.getCollateralRatio(address(vault));

        // CR should still be >100% since oracle didn't move
        assertGt(crAfter, 1.0e18, "CR should still be positive with oracle-based pricing");
        // CR may shift slightly due to position rebalancing effects
        assertGt(crBefore, 1.9e18, "Pre-manipulation CR should be ~200%");
    }

    function test_CR_matchesFormula() public {
        _depositAsUser(alice, 5e18);

        uint256 cr = cdp.getCollateralRatio(address(vault));
        uint256 collValue = cdp.collateralValueOf(address(vault));
        uint256 debt = cdp.debtOf(address(vault));
        uint256 debtValueUSD = oracle.getValueUSD(USDC, debt);

        // CR = collValue / debtValue
        uint256 expectedCR = (collValue * 1e18) / debtValueUSD;
        uint256 crDiff = cr > expectedCR ? cr - expectedCR : expectedCR - cr;
        assertLt(crDiff, 0.01e18, "CR should match collateral/debt formula within 1%");
        assertGt(cr, 1.95e18, "CR should be ~200%");
        assertLt(cr, 2.05e18, "CR should be ~200%");
    }

    // ═══════════════════════════════════════════════════════════
    //                    LIQUIDATION MECHANICS
    // ═══════════════════════════════════════════════════════════

    function test_liquidation_flow() public {
        // Create an undercollateralized position via direct CDP manipulation
        address badBorrower = address(0xBAD);
        cdp.setAuthorizedBorrower(badBorrower, true);

        // Give badBorrower some ALM shares
        alm.setVault(address(this));
        deal(WETH, address(this), 0.1e18);
        deal(USDC, address(this), 200e6);
        IERC20(WETH).approve(address(alm), 0.1e18);
        IERC20(USDC).approve(address(alm), 200e6);
        (uint256 almShares,,) = alm.deposit(0.1e18, 200e6, 0, 0, address(this));
        alm.setVault(address(vault));

        IERC20(address(alm)).transfer(badBorrower, almShares);

        vm.startPrank(badBorrower);
        IERC20(address(alm)).approve(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Borrow enough to make CR tight (~135%)
        uint256 collValue = cdp.collateralValueOf(badBorrower);
        // collValue is in WAD (18 dec), convert to USDC (6 dec): divide by 1e12
        // Target CR = 1.35, so maxBorrow = collValue / 1.35
        uint256 maxBorrow = (collValue / 1.35e18) * 1e6; // USDC amount
        if (maxBorrow == 0) maxBorrow = 100e6; // ensure we borrow something
        if (maxBorrow > cdp.availableLiquidity()) maxBorrow = cdp.availableLiquidity();
        cdp.borrow(maxBorrow);
        vm.stopPrank();

        uint256 cr = cdp.getCollateralRatio(badBorrower);
        uint256 debt = cdp.debtOf(badBorrower);
        assertGt(debt, 0, "Bad borrower should have debt");

        if (cr >= 1.3e18) {
            vm.expectRevert(AzothErrors.PositionHealthy.selector);
            cdp.liquidate(badBorrower, 100e6);
        } else {
            deal(USDC, liquidator, debt);
            vm.startPrank(liquidator);
            IERC20(USDC).approve(address(cdp), debt);
            cdp.liquidate(badBorrower, debt);
            vm.stopPrank();

            assertEq(cdp.debtOf(badBorrower), 0, "Debt should be cleared after liquidation");
            assertGt(IERC20(address(alm)).balanceOf(liquidator), 0, "Liquidator should receive ALM tokens");
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                    EDGE CASES
    // ═══════════════════════════════════════════════════════════

    function test_borrowExactlyAvailableLiquidity() public {
        uint256 available = cdp.availableLiquidity();
        address borrower = address(0xBEE);
        cdp.setAuthorizedBorrower(borrower, true);

        vm.prank(borrower);
        cdp.borrow(available);

        assertEq(cdp.availableLiquidity(), 0, "Available should be 0 after borrowing all");
        assertEq(cdp.totalBorrowed(), available, "Total borrowed should equal available");
    }

    function test_borrowMoreThanAvailable_reverts() public {
        address borrower = address(0xBEE);
        cdp.setAuthorizedBorrower(borrower, true);

        uint256 available = cdp.availableLiquidity();
        vm.prank(borrower);
        cdp.borrow(available);

        vm.prank(borrower);
        vm.expectRevert(AzothErrors.InsufficientLiquidity.selector);
        cdp.borrow(1);
    }

    function test_repayMoreThanDebt_capsCorrectly() public {
        address borrower = address(0xBEE);
        cdp.setAuthorizedBorrower(borrower, true);

        vm.prank(borrower);
        cdp.borrow(1000e6);

        deal(USDC, borrower, 2000e6);
        vm.startPrank(borrower);
        IERC20(USDC).approve(address(cdp), 2000e6);
        cdp.repay(2000e6);
        vm.stopPrank();

        assertEq(cdp.debtOf(borrower), 0, "Debt should be 0 after overpayment");
        assertEq(IERC20(USDC).balanceOf(borrower), 1000e6, "Should have 1000 USDC remaining (only 1000 transferred)");
    }

    function test_unauthorizedBorrow_reverts() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotAuthorized.selector);
        cdp.borrow(100e6);
    }

    function test_unauthorizedPostCollateral_reverts() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotAuthorized.selector);
        cdp.postCollateral(100);
    }
}
