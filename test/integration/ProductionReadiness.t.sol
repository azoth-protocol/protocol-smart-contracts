// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";

/// @title Production Readiness Tests
/// @notice Deposit/withdraw value preservation, ERC-4626 preview accuracy, clean state.
contract ProductionReadinessTest is BaseTest {
    function test_depositWithdraw_valuePreserved_singleUser() public {
        uint256 depositAmount = 1e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);
        assertGt(shares, 0, "Should receive shares");

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        assertLt(lossBps, 100, "Loss should be <1%");
        assertGe(valueOutUSD, valueInUSD * 99 / 100, "Value out should be >=99% of value in");
        assertLe(valueOutUSD, valueInUSD + 1e18, "Should not create value from nothing");
    }

    function test_depositWithdraw_valuePreserved_10ETH() public {
        uint256 depositAmount = 10e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);
        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        assertLt(lossBps, 100, "Loss should be <1% for 10 ETH");
        assertGe(valueOutUSD, valueInUSD * 99 / 100, "Value out should be >=99%");
    }

    function test_depositWithdraw_valuePreserved_twoUsers() public {
        uint256 depositAmount = 5e18;

        uint256 aliceShares = _depositAsUser(alice, depositAmount);
        uint256 aliceValueIn = oracle.getValueUSD(WETH, depositAmount);

        uint256 bobShares = _depositAsUser(bob, depositAmount);
        uint256 bobValueIn = oracle.getValueUSD(WETH, depositAmount);

        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);

        uint256 aliceValueOut = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));
        uint256 bobValueOut = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(bob)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(bob));

        assertGe(aliceValueOut, aliceValueIn * 99 / 100, "Alice value loss exceeds 1%");
        assertGe(bobValueOut, bobValueIn * 99 / 100, "Bob value loss exceeds 1%");
    }

    function test_depositRebalanceWithdraw_valuePreserved() public {
        uint256 depositAmount = 5e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);
        _rebalance();

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        assertLt(lossBps, 100, "Loss should be <1% after rebalance");
    }

    function test_depositWithdraw_cleanState() public {
        uint256 shares = _depositAsUser(alice, 1e18);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        assertEq(vault.totalSupply(), 0, "Vault should have 0 supply");
        assertEq(IERC20(WETH).balanceOf(address(vault)), 0, "Vault should hold 0 WETH");
        assertEq(IERC20(USDC).balanceOf(address(vault)), 0, "Vault should hold 0 USDC");
        assertLe(cdp.debtOf(address(vault)), 500_000, "Remaining debt should be <= $0.50 dust");
        assertEq(cdp.collateralOf(address(vault)), 0, "Vault should have 0 collateral");
    }

    function test_partialWithdraw_valuePreserved() public {
        uint256 depositAmount = 4e18;
        uint256 valueInUSD = oracle.getValueUSD(WETH, depositAmount);

        uint256 shares = _depositAsUser(alice, depositAmount);

        vm.prank(alice);
        vault.redeem(shares / 2, alice, alice);

        uint256 remaining = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(remaining, alice, alice);

        uint256 valueOutUSD = oracle.getValueUSD(WETH, IERC20(WETH).balanceOf(alice)) + oracle.getValueUSD(USDC, IERC20(USDC).balanceOf(alice));

        uint256 lossBps = ((valueInUSD - valueOutUSD) * 10_000) / valueInUSD;
        assertLt(lossBps, 100, "Combined partial withdrawal loss should be <1%");
    }

    function test_previewDeposit_matchesActual() public {
        _depositAsUser(bob, 5e18);

        uint256 depositAmount = 1e18;
        uint256 previewShares = vault.previewDeposit(depositAmount);
        uint256 actualShares = _depositAsUser(alice, depositAmount);

        uint256 diff = previewShares > actualShares ? previewShares - actualShares : actualShares - previewShares;
        uint256 diffBps = (diff * 10_000) / previewShares;
        assertLe(diffBps, 10, "Preview vs actual diff should be <=0.1%");
    }

    function test_previewRedeem_matchesActual() public {
        uint256 shares = _depositAsUser(alice, 5e18);
        _rebalance();

        uint256 previewAssets = vault.previewRedeem(shares);

        vm.prank(alice);
        vault.redeem(shares, alice, alice);

        uint256 wethBack = IERC20(WETH).balanceOf(alice);
        // previewRedeem only accounts for volatile. User also gets stables.
        // So actual WETH should be >= 95% of preview
        assertGe(wethBack, previewAssets * 95 / 100, "Actual WETH should be within 5% of preview");
    }
}
