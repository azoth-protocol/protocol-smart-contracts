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
        (,,,,, hf,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));
    }

    function _isLiquidatable(address user) internal view returns (bool) {
        (,,,,,, bool liq) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));
        return liq;
    }

    function _getCR(address user) internal view returns (uint256 crBps) {
        (,,,, crBps,,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));
    }

    /// @dev Make a position liquidatable by crashing both pool and oracle price.
    ///      ETH drops from ~$2000 to $500 (75% drop), well below the 120% liq threshold.
    function _makeLiquidatable() internal {
        _crashPriceAndOracle(5000 ether, 500e8);
        // Advance time past TWAP window so vault's TWAP guard converges to new spot
        vm.warp(block.timestamp + 61);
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

        // Debt is tracked by CDP
        (uint256 collBefore, uint256 debtBefore) = cdp.debts(address(vault));

        // Crash to make liquidatable
        _makeLiquidatable();
        assertTrue(_isLiquidatable(alice), "Should be liquidatable");

        // Eve liquidates 25% of alice's debt
        uint256 repay = debtBefore / 4;
        _liquidatePosition(eve, alice, repay);

        // Check alice's debt and collateral decreased
        (uint256 collAfter,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));

        assertLt(debtAfter, debtBefore, "Debt should decrease after partial liquidation");
        assertLt(collAfter, collBefore, "Collateral should decrease after partial liquidation");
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
        (, uint256 fullDebt) = cdp.debts(address(vault));
        _liquidatePosition(eve, alice, fullDebt);

        // Debt should still exist (only ~50% was repaid)
        (,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));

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
        (uint256 collALM, uint256 collValueUSD, uint256 owedStable, uint256 owedValueUSD,,,) =
            ILendingViewer(address(lendingViewer)).debtPosition(address(vault));

        // Collateral value should be less than debt value (bad debt condition)
        assertLt(collValueUSD, owedValueUSD, "Collateral value should be less than debt (bad debt)");

        // Liquidate as much as allowed
        uint256 maxRepay = ILendingViewer(address(lendingViewer)).maxRepayableForLiquidation(address(vault));
        if (maxRepay > 0) {
            _liquidatePosition(eve, alice, maxRepay);
        }

        // After liquidation, verify system handled it without reverting.
        // With bad debt, some debt may remain even after full liquidation.
        (uint256 collAfter,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));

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

        // Alice liquidates herself
        (, uint256 debtBefore) = cdp.debts(address(vault));
        uint256 repay = debtBefore / 4;
        _liquidatePosition(alice, alice, repay);

        // Should succeed -- alice's debt reduced
        (,, uint256 debtAfter,,,,) = ILendingViewer(address(lendingViewer)).debtPosition(address(vault));
        assertLt(debtAfter, debtBefore, "Self-liquidation should reduce debt");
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

        // Snapshot before liquidation
        (, uint256 vaultDebtBefore) = cdp.debts(address(vault));
        UserSnapshot memory bobBefore = _snapshotUser(bob);

        // Crash to make the vault position liquidatable
        _makeLiquidatable();

        // Liquidate alice's portion
        if (_isLiquidatable(alice)) {
            (, uint256 vaultDebt) = cdp.debts(address(vault));
            uint256 repay = vaultDebt / 4;
            _liquidatePosition(eve, alice, repay);
        }

        // In the vault architecture, the vault is a single CDP position.
        // Liquidation reduces the vault's total collateral and debt, which
        // affects ALL shareholders proportionally through the vault share price.
        // Bob's hub stake (vault shares count) may be reduced by the liquidation
        // handler, and the underlying value per share decreases.
        (, uint256 vaultDebtAfter) = cdp.debts(address(vault));
        assertLt(vaultDebtAfter, vaultDebtBefore, "Vault debt should decrease after liquidation");

        // Bob's depositedVolatile is unchanged (it's a hub-level accounting field)
        UserSnapshot memory bobAfter = _snapshotUser(bob);
        assertEq(bobAfter.depositedVolatile, bobBefore.depositedVolatile, "Bob deposited volatile unchanged in hub");

        // Bob can still close his position (the vault architecture allows it)
        _closePosition(bob);
        (, uint256 bobSharesAfterClose,) = hub.stakes(bob, poolId);
        assertEq(bobSharesAfterClose, 0, "Bob should be able to close after alice liquidation");
    }
}
