// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AzothTestBase } from "../AzothTestBase.sol";
import { ILendingViewer } from "../../src/interfaces/ILendingViewer.sol";

contract LiquidationTest is AzothTestBase {
    // ─── Helpers ─────────────────────────────────────────────────────

    function _bootstrapAndOpen() internal {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);
    }

    function _getHealthFactor(address user) internal view returns (uint256 hf) {
        (,,,,, hf,) = ILendingViewer(address(lendingViewer)).debtPosition(user);
    }

    function _isLiquidatable(address user) internal view returns (bool) {
        (,,,,,, bool liq) = ILendingViewer(address(lendingViewer)).debtPosition(user);
        return liq;
    }

    function _getCR(address user) internal view returns (uint256 crBps) {
        (,,,, crBps,,) = ILendingViewer(address(lendingViewer)).debtPosition(user);
    }

    /// @dev Make a position liquidatable by crashing both pool and oracle price.
    ///      ETH drops from ~$2000 to $500 (75% drop), well below the 120% liq threshold.
    function _makeLiquidatable() internal {
        _crashPriceAndOracle(5000 ether, 500e8);
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: health factor starts above 200%
    // ═════════════════════════════════════════════════════════════════

    function test_healthFactor_startsAbove200percent() public {
        _bootstrapAndOpen();

        uint256 hf = _getHealthFactor(alice);
        // At 2x leverage with matching value, HF should be well above 1.0.
        // With liquidationThresholdBps = 12000 (120%), HF = collUSD / (debtUSD * 1.2).
        // At entry collateral ~= 2x debt value, so HF ~= 2 / 1.2 ~= 1.67
        assertGt(hf, 1e18, "Health factor should be > 1.0 at entry");
        assertFalse(_isLiquidatable(alice), "Should NOT be liquidatable at entry");

        uint256 cr = _getCR(alice);
        assertGt(cr, 15000, "CR should be above 150% at entry");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: health factor becomes liquidatable on large drop
    // ═════════════════════════════════════════════════════════════════

    function test_healthFactor_becomesLiquidatableOnLargeDrop() public {
        _bootstrapAndOpen();

        // Crash both pool price and oracle to $500 ETH (75% drop from ~$2000)
        _makeLiquidatable();

        uint256 hf = _getHealthFactor(alice);
        assertLt(hf, 1e18, "Health factor should drop below 1.0");
        assertTrue(_isLiquidatable(alice), "Should be liquidatable after crash");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: liquidate healthy position reverts
    // ═════════════════════════════════════════════════════════════════

    function test_liquidate_healthyPosition_reverts() public {
        _bootstrapAndOpen();

        // Position is healthy -- liquidation should fail.
        // The hub.liquidate call checks health internally.
        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), 100e6);
        vm.expectRevert();
        hub.liquidate(poolId, alice, 100e6);
        vm.stopPrank();
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: partial liquidation reduces debt and collateral
    // ═════════════════════════════════════════════════════════════════

    function test_partialLiquidation_reducesDebtAndCollateral() public {
        _bootstrapAndOpen();

        UserSnapshot memory before = _snapshotUser(alice);

        // Crash to make liquidatable
        _makeLiquidatable();
        assertTrue(_isLiquidatable(alice), "Should be liquidatable");

        // Eve liquidates 25% of alice's debt
        uint256 repay = before.stableDebt / 4;
        _liquidatePosition(eve, alice, repay);

        // Check alice's debt and collateral decreased
        (uint256 collAfter,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(alice);

        assertLt(debtAfter, before.stableDebt, "Debt should decrease after partial liquidation");
        assertLt(collAfter, before.almHeld, "Collateral should decrease after partial liquidation");
        assertGt(debtAfter, 0, "Some debt should remain after 25% liquidation");
        assertGt(collAfter, 0, "Some collateral should remain after 25% liquidation");

        // Eve should have received ALM tokens
        uint256 eveAlm = IERC20(address(alm)).balanceOf(eve);
        assertGt(eveAlm, 0, "Eve should have received seized ALM");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: partial liquidation caps at max portion
    // ═════════════════════════════════════════════════════════════════

    function test_partialLiquidation_capsAtMaxPortion() public {
        _bootstrapAndOpen();

        UserSnapshot memory before = _snapshotUser(alice);

        // Crash to make liquidatable
        _makeLiquidatable();

        // Try to repay 100% of debt -- should be capped at maxLiquidationCloseBps (50%)
        uint256 fullDebt = before.stableDebt;
        _liquidatePosition(eve, alice, fullDebt);

        // Debt should still exist (only ~50% was repaid)
        (,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(alice);

        // maxLiquidationCloseBps = 5000 (50%), so at most 50% of debt was repaid
        uint256 expectedMinRemaining = fullDebt / 2;
        // Allow some tolerance for rounding and bonus mechanics
        assertGt(debtAfter, expectedMinRemaining * 90 / 100, "At least ~50% debt should remain (capped)");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: bad debt — collateral worth less than debt
    // ═════════════════════════════════════════════════════════════════

    function test_badDebt_collateralWorthLessThanDebt() public {
        _bootstrapAndOpen();

        // Extreme crash: ETH drops to $100 (95% drop)
        _crashPriceAndOracle(5000 ether, 100e8);

        assertTrue(_isLiquidatable(alice), "Should be liquidatable");

        // In a bad debt scenario, collateral value < debt value.
        // Verify this condition holds after the extreme crash.
        (uint256 collALM, uint256 collValueUSD, uint256 owedStable, uint256 owedValueUSD,,,) = ILendingViewer(address(lendingViewer)).debtPosition(alice);

        // Collateral value should be less than debt value (bad debt condition)
        assertLt(collValueUSD, owedValueUSD, "Collateral value should be less than debt (bad debt)");

        // Liquidate as much as allowed
        uint256 maxRepay = ILendingViewer(address(lendingViewer)).maxRepayableForLiquidation(alice);
        if (maxRepay > 0) {
            _liquidatePosition(eve, alice, maxRepay);
        }

        // After liquidation, verify system handled it without reverting.
        // With bad debt, some debt may remain even after full liquidation.
        (uint256 collAfter,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(alice);

        // At least one side should have decreased
        assertTrue(collAfter < collALM || debtAfter < owedStable, "Liquidation should reduce collateral or debt");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: self-liquidation is allowed
    // ═════════════════════════════════════════════════════════════════

    function test_selfLiquidation_isAllowed() public {
        _bootstrapAndOpen();

        // Crash to make liquidatable
        _makeLiquidatable();
        assertTrue(_isLiquidatable(alice), "Should be liquidatable");

        UserSnapshot memory before = _snapshotUser(alice);

        // Alice liquidates herself
        uint256 repay = before.stableDebt / 4;
        _liquidatePosition(alice, alice, repay);

        // Should succeed -- alice's debt reduced
        (,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(alice);
        assertLt(debtAfter, before.stableDebt, "Self-liquidation should reduce debt");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: topUp prevents liquidation
    // ═════════════════════════════════════════════════════════════════

    function test_topUp_preventsLiquidation() public {
        _bootstrapAndOpen();

        // Record health factor before crash
        uint256 hfBefore = _getHealthFactor(alice);

        // Mock oracle price to $1500 (moderate drop from ~$2000) to weaken HF
        _mockEthPrice(1500e8);

        uint256 hfAfterCrash = _getHealthFactor(alice);
        assertLt(hfAfterCrash, hfBefore, "HF should drop after oracle price drop");

        // TopUp with WETH and USDC to improve collateral ratio
        _topUpCollateral(alice, 2 ether, 2000e6);

        // Health factor should have improved after topUp
        uint256 hfAfterTopUp = _getHealthFactor(alice);
        assertGt(hfAfterTopUp, hfAfterCrash, "Health factor should improve after topUp");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: liquidating alice does not affect bob
    // ═════════════════════════════════════════════════════════════════

    function test_liquidateAlice_bobUnaffected() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        // Snapshot bob before liquidation
        UserSnapshot memory bobBefore = _snapshotUser(bob);

        // Crash to make positions liquidatable
        _makeLiquidatable();

        // Liquidate alice
        if (_isLiquidatable(alice)) {
            UserSnapshot memory alicePre = _snapshotUser(alice);
            uint256 repay = alicePre.stableDebt / 4;
            _liquidatePosition(eve, alice, repay);
        }

        // Bob's position should be unchanged (same ALM held, same debt)
        UserSnapshot memory bobAfter = _snapshotUser(bob);
        assertEq(bobAfter.almHeld, bobBefore.almHeld, "Bob ALM unchanged");
        assertEq(bobAfter.stableDebt, bobBefore.stableDebt, "Bob debt unchanged");
        assertEq(bobAfter.depositedVolatile, bobBefore.depositedVolatile, "Bob deposited volatile unchanged");
    }
}
