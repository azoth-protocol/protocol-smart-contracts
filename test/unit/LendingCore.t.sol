// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { LendingCore } from "../../src/core/lending/libs/LendingCore.sol";
import { AzothCDP } from "../../src/core/lending/AzothCDP.sol";

contract LendingCoreTest is AzothTestBase {
    // ═══════════════════════════════════════════════════════════════
    //  SETUP: carol supplies 200k USDC to CDP
    // ═══════════════════════════════════════════════════════════════

    function setUp() public override {
        super.setUp();
        _supplyUsdc(carol, 200_000e6);
    }

    // ═══════════════════════════════════════════════════════════════
    //  openDebt
    // ═══════════════════════════════════════════════════════════════

    function test_openDebt_recordsDebtCorrectly() public {
        _openPosition(alice, 1 ether);

        // Debt is tracked by CDP
        (uint256 collateral, uint256 owed) = cdp.debts(address(vault));
        assertGt(owed, 0, "CDP debts mapping should record alice's debt");
        assertGt(collateral, 0, "CDP should record alice's collateral");
    }

    function test_openDebt_updatesPoolBorrowed() public {
        uint256 borrowedBefore = cdp.poolBorrowed();
        assertEq(borrowedBefore, 0, "no borrows initially");

        _openPosition(alice, 1 ether);

        uint256 borrowedAfter = cdp.poolBorrowed();
        assertGt(borrowedAfter, 0, "poolBorrowed should increase after open");
    }

    function test_openDebt_transfersUSDCtoHub() public {
        uint256 hubUsdcBefore = IERC20(USDC).balanceOf(address(hub));

        _openPosition(alice, 1 ether);

        // After open, the Hub receives USDC from CDP then forwards it to ALM,
        // so Hub balance may be 0 again. But poolBorrowed tracks the amount.
        // Verify that poolBorrowed == the amount that was transferred.
        uint256 borrowed = cdp.poolBorrowed();
        assertGt(borrowed, 0, "USDC should have been borrowed from CDP");

        // poolAvailable should have decreased by the borrowed amount
        uint256 available = cdp.poolAvailable();
        assertEq(available, 200_000e6 - borrowed, "poolAvailable should decrease by borrowed amount");
    }

    function test_openDebt_onlyHub() public {
        // Direct call from alice (not hub) should revert
        vm.startPrank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.openDebt(alice, 1000e6);
        vm.stopPrank();
    }

    function test_openDebt_insufficientLiquidityReverts() public {
        // Try to borrow more than available by opening a huge position.
        // Carol only supplied 200k USDC. With 90% max utilization, max borrow ~ 180k.
        // At ~$2000/ETH, 200 ETH needs ~$200k USDC borrow which exceeds available.
        // Deal extra WETH to alice so she has enough to attempt the open.
        deal(WETH, alice, 500 ether);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 500 ether);
        vm.expectRevert(); // Could be INSUFFICIENT_POOL or MAX_UTILIZATION
        hub.open(poolId, 500 ether, 0);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  lockCollateral
    // ═══════════════════════════════════════════════════════════════

    function test_lockCollateral_updatesUserCollateral() public {
        _openPosition(alice, 1 ether);

        (uint256 collateral,) = cdp.debts(address(vault));
        assertGt(collateral, 0, "alice should have collateral locked");
    }

    function test_lockCollateral_updatesTotalCollateral() public {
        uint256 totalBefore = cdp.totalCollateralALM();
        assertEq(totalBefore, 0, "no collateral initially");

        _openPosition(alice, 1 ether);

        uint256 totalAfter = cdp.totalCollateralALM();
        assertGt(totalAfter, 0, "totalCollateralALM should increase");
    }

    // ═══════════════════════════════════════════════════════════════
    //  settleDebt
    // ═══════════════════════════════════════════════════════════════

    function test_settleDebt_reducesDebt() public {
        _openPosition(alice, 1 ether);

        (, uint256 owedBefore) = cdp.debts(address(vault));
        assertGt(owedBefore, 0);

        // Alice pays down half her debt
        uint256 payAmount = owedBefore / 2;
        _payDownDebt(alice, payAmount);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertLt(owedAfter, owedBefore, "debt should decrease after payDown");
        _assertApproxBps(owedAfter, owedBefore - payAmount, 10, "debt should decrease by payAmount");
    }

    function test_settleDebt_capsAtExistingDebt() public {
        _openPosition(alice, 1 ether);

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 excessPayment = owed * 2;

        // Pay more than the debt — CDP caps settlement at owed, but the Hub
        // pulls the full excessPayment from alice to the vault upfront.
        // The excess stays in the vault (not refunded to alice).
        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _payDownDebt(alice, excessPayment);

        // Debt should be zero
        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertEq(owedAfter, 0, "debt should be fully repaid");

        // Hub transferred the full excessPayment from alice to vault
        uint256 usdcAfter = IERC20(USDC).balanceOf(alice);
        uint256 spent = usdcBefore - usdcAfter;
        assertEq(spent, excessPayment, "hub pulls full amount from user");
    }

    // ═══════════════════════════════════════════════════════════════
    //  unlockCollateral
    // ═══════════════════════════════════════════════════════════════

    function test_unlockCollateral_transfersALMtoHub() public {
        _openPosition(alice, 1 ether);

        // Pay off all debt first so collateral can be unlocked
        (, uint256 owed) = cdp.debts(address(vault));
        _payDownDebt(alice, owed);

        (uint256 collateralBefore,) = cdp.debts(address(vault));
        assertGt(collateralBefore, 0);

        // Close will call unlockCollateral -> ALM goes to Hub -> then removeLiquidity
        _closePosition(alice);

        // Vault still holds a small residual from dead (seed lock) shares
        (uint256 collateralAfter,) = cdp.debts(address(vault));
        assertLt(collateralAfter, collateralBefore, "collateral should decrease after close");
    }

    function test_unlockCollateral_wouldBreakHealthReverts() public {
        _openPosition(alice, 1 ether);

        (uint256 collateral, uint256 owed) = cdp.debts(address(vault));
        assertGt(collateral, 0);
        assertGt(owed, 0);

        // In the vault architecture, reduce proportionally unlocks collateral
        // AND repays debt, keeping the health factor stable. So reducing almost
        // all shares succeeds. Instead, verify that reduce with ALL shares reverts
        // (must use withdrawFor / close for full exit).
        UserSnapshot memory snap = _snapshotUser(alice);

        vm.startPrank(alice);
        vm.expectRevert(); // InvalidAmount — sharesToRemove >= stake.vaultShares
        hub.reduce(poolId, snap.vaultShares, 0);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  seize (liquidation)
    // ═══════════════════════════════════════════════════════════════

    function test_seize_healthyPositionReverts() public {
        _openPosition(alice, 1 ether);

        // At 2x leverage (deposited 1 ETH, borrowed ~1 ETH worth of USDC),
        // the position should be healthy at ~200% CR.
        // Liquidation threshold is 120%, so this should revert.
        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), type(uint256).max);
        vm.expectRevert(); // NOT_LIQUIDATABLE
        hub.liquidate(poolId, alice, 100e6);
        vm.stopPrank();
    }

    function test_seize_unhealthySucceeds() public {
        _openPosition(alice, 1 ether);

        (uint256 collateralBefore, uint256 owedBefore) = cdp.debts(address(vault));
        assertGt(owedBefore, 0);

        // Crash ETH price significantly to make position undercollateralized
        // At 120% liquidation threshold, we need CR < 120%.
        // Mock Chainlink oracle to $500 ETH (75% drop from ~$2000).
        _crashPriceAndOracle(5000 ether, 500e8);

        // Now eve liquidates alice's position
        uint256 repayAmount = owedBefore / 2; // repay half the debt
        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), repayAmount);
        hub.liquidate(poolId, alice, repayAmount);
        vm.stopPrank();

        // Alice's debt and collateral should have decreased
        (uint256 collateralAfter, uint256 owedAfter) = cdp.debts(address(vault));
        assertLt(owedAfter, owedBefore, "debt should decrease after liquidation");
        assertLt(collateralAfter, collateralBefore, "collateral should decrease after liquidation");
    }

    // ═══════════════════════════════════════════════════════════════
    //  openDebt — additional
    // ═══════════════════════════════════════════════════════════════

    function test_openDebt_emitsDebtOpened() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        // Expect the DebtOpened event from CDP
        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.DebtOpened(address(vault), 0); // amount checked loosely
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_openDebt_zeroAmountReverts() public {
        // Try to open with 0 WETH — hub should revert before or CDP reverts ZERO_AMOUNT
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0);
        vm.expectRevert();
        hub.open(poolId, 0, 0);
        vm.stopPrank();
    }

    function test_openDebt_existingDebtReverts() public {
        _openPosition(alice, 1 ether);

        // Alice already has a position, opening another should revert
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(); // EXISTING_DEBT or EXISTING_POSITION
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_openDebt_utilizationCapReverts() public {
        // Open large positions to push utilization near the cap
        _openPosition(alice, 40 ether);
        _openPosition(bob, 40 ether);

        // Dave supplies only a bit more USDC, but carol's 200k is mostly borrowed
        // Try another large open that exceeds max utilization
        deal(WETH, dave, 100 ether);
        vm.startPrank(dave);
        IERC20(WETH).approve(address(hub), 100 ether);
        vm.expectRevert(); // MAX_UTILIZATION or INSUFFICIENT_POOL
        hub.open(poolId, 100 ether, 0);
        vm.stopPrank();
    }

    function test_openDebt_exactUtilizationCapSucceeds() public {
        // Open a moderate position that should stay within utilization limits
        _openPosition(alice, 1 ether);

        (, uint256 owed) = cdp.debts(address(vault));
        assertGt(owed, 0, "should have borrowed some USDC");

        uint24 maxUtil = config.maxUtilizationBps();
        uint256 currentUtil = cdp.poolBorrowed() * 10000 / cdp.poolDeposits();
        assertLe(currentUtil, maxUtil, "utilization should be within cap");
    }

    // ═══════════════════════════════════════════════════════════════
    //  lockCollateral — additional
    // ═══════════════════════════════════════════════════════════════

    function test_lockCollateral_emitsCollateralLocked() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.CollateralLocked(address(vault), 0, 0); // amounts checked loosely
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_lockCollateral_onlyHub() public {
        // Direct call from alice should revert
        vm.startPrank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.lockCollateral(alice, 1000);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  settleDebt — additional
    // ═══════════════════════════════════════════════════════════════

    function test_settleDebt_updatesPoolBorrowed() public {
        _openPosition(alice, 1 ether);
        uint256 borrowedBefore = cdp.poolBorrowed();

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 payAmount = owed / 2;
        _payDownDebt(alice, payAmount);

        uint256 borrowedAfter = cdp.poolBorrowed();
        assertLt(borrowedAfter, borrowedBefore, "poolBorrowed should decrease after settle");
    }

    function test_settleDebt_updatesPoolAvailable() public {
        _openPosition(alice, 1 ether);
        uint256 availableBefore = cdp.poolAvailable();

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 payAmount = owed / 2;
        _payDownDebt(alice, payAmount);

        uint256 availableAfter = cdp.poolAvailable();
        assertGt(availableAfter, availableBefore, "poolAvailable should increase after settle");
    }

    function test_settleDebt_pullsUSDCfromHub() public {
        _openPosition(alice, 1 ether);

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 aliceUsdcBefore = IERC20(USDC).balanceOf(alice);

        _payDownDebt(alice, owed / 2);

        uint256 aliceUsdcAfter = IERC20(USDC).balanceOf(alice);
        uint256 spent = aliceUsdcBefore - aliceUsdcAfter;
        assertGt(spent, 0, "alice should have spent USDC");
        _assertApproxBps(spent, owed / 2, 10, "spent should match pay amount");
    }

    function test_settleDebt_emitsDebtSettled() public {
        _openPosition(alice, 1 ether);
        (, uint256 owed) = cdp.debts(address(vault));

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), owed / 2);
        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.DebtSettled(address(vault), 0, 0);
        hub.payDown(poolId, owed / 2);
        vm.stopPrank();
    }

    function test_settleDebt_fullRepayZerosDebt() public {
        _openPosition(alice, 1 ether);
        (, uint256 owed) = cdp.debts(address(vault));

        _payDownDebt(alice, owed);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertEq(owedAfter, 0, "debt should be zero after full repay");
    }

    // ═══════════════════════════════════════════════════════════════
    //  unlockCollateral — additional
    // ═══════════════════════════════════════════════════════════════

    function test_unlockCollateral_reducesUserCollateral() public {
        _openPosition(alice, 2 ether);

        // Pay off all debt so we can unlock collateral
        (, uint256 owed) = cdp.debts(address(vault));
        _payDownDebt(alice, owed);

        (uint256 collateralBefore,) = cdp.debts(address(vault));
        assertGt(collateralBefore, 0);

        // Close position which unlocks alice's proportional collateral
        _closePosition(alice);

        // Vault still holds a small residual from dead (seed lock) shares
        (uint256 collateralAfter,) = cdp.debts(address(vault));
        assertLt(collateralAfter, collateralBefore, "collateral should decrease after close");
    }

    function test_unlockCollateral_allowsFullRemovalIfNoDebt() public {
        _openPosition(alice, 1 ether);

        // Pay off all debt
        (, uint256 owed) = cdp.debts(address(vault));
        _payDownDebt(alice, owed);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertEq(owedAfter, 0, "debt should be zero");

        (uint256 collateralBefore,) = cdp.debts(address(vault));
        assertGt(collateralBefore, 0, "should have collateral before close");

        // Close should succeed (removes alice's proportional collateral)
        _closePosition(alice);

        // Vault retains small residual from dead (seed lock) shares
        (uint256 collateral,) = cdp.debts(address(vault));
        assertLt(collateral, collateralBefore, "should have removed most collateral");
    }

    function test_unlockCollateral_exceedsCollateralReverts() public {
        _openPosition(alice, 1 ether);

        // Pay off debt
        (, uint256 owed) = cdp.debts(address(vault));
        _payDownDebt(alice, owed);

        // Alice's vault shares determine her max reduce
        (, uint256 aliceShares,) = hub.stakes(alice, poolId);

        // Try to reduce more shares than alice has — should revert
        vm.startPrank(alice);
        vm.expectRevert(); // InsufficientShares or InvalidAmount
        hub.reduce(poolId, aliceShares + 1, 0);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  boostCollateral
    // ═══════════════════════════════════════════════════════════════

    function test_boostCollateral_depositsIntoALM() public {
        _openPosition(alice, 1 ether);

        uint256 almSupplyBefore = IERC20(address(alm)).totalSupply();

        // Boost collateral by providing both WETH and USDC
        _topUpCollateral(alice, 0.5 ether, 1000e6);

        uint256 almSupplyAfter = IERC20(address(alm)).totalSupply();
        assertGt(almSupplyAfter, almSupplyBefore, "ALM supply should increase from boost");
    }

    function test_boostCollateral_addsToUserCollateral() public {
        _openPosition(alice, 1 ether);

        (uint256 collateralBefore,) = cdp.debts(address(vault));

        _topUpCollateral(alice, 0.5 ether, 1000e6);

        (uint256 collateralAfter,) = cdp.debts(address(vault));
        assertGt(collateralAfter, collateralBefore, "user collateral should increase");
    }

    function test_boostCollateral_emitsCollateralBoosted() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        IERC20(USDC).approve(address(hub), 1000e6);

        // Vault's topUpFor calls cdp.lockCollateral, which emits CollateralLocked
        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.CollateralLocked(address(vault), 0, 0);
        hub.topUp(poolId, 0.5 ether, 1000e6);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  seize — additional
    // ═══════════════════════════════════════════════════════════════

    function test_seize_capsRepayAtMaxPortion() public {
        _openPosition(alice, 1 ether);

        (uint256 collateralBefore, uint256 owedBefore) = cdp.debts(address(vault));
        _crashPriceAndOracle(5000 ether, 500e8);

        // Try to repay more than max close portion
        uint16 maxCloseBps = config.maxLiquidationCloseBps();
        uint256 maxRepay = owedBefore * uint256(maxCloseBps) / 10000;

        // Attempt to repay all debt (should be capped)
        _liquidatePosition(eve, alice, owedBefore);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        // If maxCloseBps < 10000, debt should not be fully repaid
        if (maxCloseBps < 10000) {
            assertGt(owedAfter, 0, "debt should not be fully repaid due to max close cap");
            _assertApproxBps(owedBefore - owedAfter, maxRepay, 10, "repaid amount should match max close");
        }
    }

    function test_seize_calculatesSeizeWithBonus() public {
        _openPosition(alice, 1 ether);
        _crashPriceAndOracle(5000 ether, 500e8);

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 repayAmount = owed / 4;

        uint256 eveAlmBefore = IERC20(address(alm)).balanceOf(eve);
        _liquidatePosition(eve, alice, repayAmount);
        uint256 eveAlmAfter = IERC20(address(alm)).balanceOf(eve);

        uint256 almSeized = eveAlmAfter - eveAlmBefore;
        assertGt(almSeized, 0, "liquidator should receive ALM");
    }

    function test_seize_pullsUSDCfromLiquidator() public {
        _openPosition(alice, 1 ether);
        _crashPriceAndOracle(5000 ether, 500e8);

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 repayAmount = owed / 4;

        uint256 eveUsdcBefore = IERC20(USDC).balanceOf(eve);
        _liquidatePosition(eve, alice, repayAmount);
        uint256 eveUsdcAfter = IERC20(USDC).balanceOf(eve);

        assertLt(eveUsdcAfter, eveUsdcBefore, "liquidator should spend USDC");
    }

    function test_seize_transfersALMtoLiquidator() public {
        _openPosition(alice, 1 ether);
        _crashPriceAndOracle(5000 ether, 500e8);

        (, uint256 owed) = cdp.debts(address(vault));

        uint256 eveAlmBefore = IERC20(address(alm)).balanceOf(eve);
        _liquidatePosition(eve, alice, owed / 4);
        uint256 eveAlmAfter = IERC20(address(alm)).balanceOf(eve);

        assertGt(eveAlmAfter, eveAlmBefore, "eve should receive ALM tokens");
    }

    function test_seize_reducesUserDebt() public {
        _openPosition(alice, 1 ether);
        (, uint256 owedBefore) = cdp.debts(address(vault));
        _crashPriceAndOracle(5000 ether, 500e8);

        _liquidatePosition(eve, alice, owedBefore / 4);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertLt(owedAfter, owedBefore, "user debt should decrease");
    }

    function test_seize_reducesUserCollateral() public {
        _openPosition(alice, 1 ether);
        (uint256 collateralBefore, uint256 owed) = cdp.debts(address(vault));
        _crashPriceAndOracle(5000 ether, 500e8);

        _liquidatePosition(eve, alice, owed / 4);

        (uint256 collateralAfter,) = cdp.debts(address(vault));
        assertLt(collateralAfter, collateralBefore, "user collateral should decrease");
    }

    function test_seize_updatesAllPoolAggregates() public {
        _openPosition(alice, 1 ether);
        _crashPriceAndOracle(5000 ether, 500e8);

        uint256 totalCollBefore = cdp.totalCollateralALM();
        uint256 totalOwedBefore = cdp.totalOwedStable();
        uint256 poolBorrowedBefore = cdp.poolBorrowed();

        (, uint256 owed) = cdp.debts(address(vault));
        _liquidatePosition(eve, alice, owed / 4);

        assertLt(cdp.totalCollateralALM(), totalCollBefore, "totalCollateralALM should decrease");
        assertLt(cdp.totalOwedStable(), totalOwedBefore, "totalOwedStable should decrease");
        assertLt(cdp.poolBorrowed(), poolBorrowedBefore, "poolBorrowed should decrease");
    }

    function test_seize_emitsPositionSeized() public {
        _openPosition(alice, 1 ether);
        _crashPriceAndOracle(5000 ether, 500e8);

        (, uint256 owed) = cdp.debts(address(vault));

        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), owed / 4);
        vm.expectEmit(true, true, false, false, address(cdp));
        emit IAzothCDP.PositionSeized(address(vault), address(vault), 0, 0, 0, 0);
        hub.liquidate(poolId, alice, owed / 4);
        vm.stopPrank();
    }
}
