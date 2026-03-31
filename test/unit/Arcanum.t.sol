// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Arcanum (CDP) Unit Tests
/// @notice Supply, borrow, repay, collateral, CR, access control.
contract ArcanumTest is BaseTest {
    function test_supply() public {
        // BaseTest already supplied 500k from `supplier`
        assertEq(cdp.totalSupplied(), 500_000e6, "Total supplied should be 500k from setUp");
        assertEq(cdp.suppliedAmount(supplier), 500_000e6, "Supplier balance should be 500k");
        assertEq(cdp.availableLiquidity(), 500_000e6, "All liquidity should be available");
    }

    function test_supply_additionalDeposit() public {
        address supplier2 = address(0x5100);
        deal(USDC, supplier2, 10_000e6);

        vm.startPrank(supplier2);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        vm.stopPrank();

        assertEq(cdp.totalSupplied(), 510_000e6, "Total supplied should include new deposit");
        assertEq(cdp.suppliedAmount(supplier2), 10_000e6, "Supplier2 balance should be 10k");
        assertEq(cdp.availableLiquidity(), 510_000e6, "All liquidity should be available");
    }

    function test_borrow_throughVaultDeposit() public {
        uint256 availBefore = cdp.availableLiquidity();

        _depositAsUser(alice, 1e18);

        uint256 debt = cdp.debtOf(address(vault));
        uint256 availAfter = cdp.availableLiquidity();

        assertGt(debt, 500e6, "Vault should have meaningful debt from 1 WETH deposit");
        assertLt(debt, 5000e6, "Debt should be reasonable for 1 WETH");
        assertEq(availBefore - availAfter, debt, "Available liquidity should decrease by debt amount");
        assertEq(cdp.totalBorrowed(), debt, "Total borrowed should equal vault debt");
    }

    function test_repay_throughVaultRedeem() public {
        uint256 shares = _depositAsUser(alice, 1e18);
        uint256 debtBefore = cdp.debtOf(address(vault));
        assertGt(debtBefore, 0, "Should have debt before redeem");

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 debtAfter = cdp.debtOf(address(vault));
        // Debt should be zero or dust after full withdrawal
        assertLe(debtAfter, 500_000, "Remaining debt should be <= $0.50 dust");
    }

    function test_collateral_postedOnDeposit() public {
        assertEq(cdp.collateralOf(address(vault)), 0, "No collateral before deposit");

        _depositAsUser(alice, 1e18);

        uint256 collateral = cdp.collateralOf(address(vault));
        uint256 collateralValue = cdp.collateralValueOf(address(vault));

        assertGt(collateral, 0, "Vault should have collateral (ALM shares)");
        assertGt(collateralValue, 1000e18, "Collateral should be worth >$1000");
        assertLt(collateralValue, 10_000e18, "Collateral should be worth <$10000 for 1 WETH deposit");
    }

    function test_collateralRatio() public {
        _depositAsUser(alice, 1e18);

        uint256 cr = cdp.getCollateralRatio(address(vault));
        assertGt(cr, 1.9e18, "CR should be ~200% (>190%)");
        assertLt(cr, 2.1e18, "CR should be ~200% (<210%)");

        // Verify CR = collateralValueUSD / debtValueUSD
        uint256 collValue = cdp.collateralValueOf(address(vault));
        uint256 debtValue = oracle.getValueUSD(USDC, cdp.debtOf(address(vault)));
        uint256 expectedCR = (collValue * 1e18) / debtValue;
        uint256 crDiff = cr > expectedCR ? cr - expectedCR : expectedCR - cr;
        assertLt(crDiff, 0.01e18, "CR should match collateral/debt ratio within 1%");
    }

    function test_unauthorizedBorrower_reverts() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotAuthorized.selector);
        cdp.borrow(1000e6);
    }

    function test_withdrawSupply() public {
        vm.prank(supplier);
        cdp.withdrawSupply(200_000e6);

        assertEq(cdp.suppliedAmount(supplier), 300_000e6, "Supplier balance should decrease");
        assertEq(cdp.totalSupplied(), 300_000e6, "Total supplied should decrease");
        assertEq(cdp.availableLiquidity(), 300_000e6, "Available liquidity should decrease");
    }

    function test_withdrawSupply_moreThanSupplied_reverts() public {
        vm.prank(supplier);
        vm.expectRevert(AzothErrors.InsufficientSupply.selector);
        cdp.withdrawSupply(600_000e6);
    }

    function test_withdrawSupply_blockedByBorrows() public {
        _depositAsUser(alice, 100e18); // Creates large borrow
        uint256 available = cdp.availableLiquidity();
        uint256 supplied = cdp.suppliedAmount(supplier);

        assertLt(available, supplied, "Available should be less than supplied");

        vm.prank(supplier);
        vm.expectRevert(AzothErrors.InsufficientLiquidity.selector);
        cdp.withdrawSupply(supplied);

        // But CAN withdraw what's available
        vm.prank(supplier);
        cdp.withdrawSupply(available);
        assertEq(cdp.availableLiquidity(), 0, "No liquidity left");
    }
}
