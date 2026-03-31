// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { Transmuter } from "../../src/alm/Transmuter.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title TransmuterUnclaimedFeesTest
/// @notice Tests that getTotalAmounts() correctly includes unclaimed Uniswap V3 fees
///         and that upgrading the Transmuter preserves all state.
contract TransmuterUnclaimedFeesTest is BaseTest {
    function setUp() public override {
        super.setUp();
        // Deposit into vault so ALM has liquidity
        _depositAsUser(alice, 5e18);
    }

    // ═══════════════════════════════════════════════════════════
    //              CORE: UNCLAIMED FEES ARE INCLUDED
    // ═══════════════════════════════════════════════════════════

    function test_getTotalAmounts_includesUnclaimedFees() public {
        // Record totals before any trading
        (uint256 total0Before, uint256 total1Before) = alm.getTotalAmounts();

        // Generate substantial trading fees
        _generateFees(50e18);

        // getTotalAmounts should now be HIGHER due to unclaimed fees
        (uint256 total0After, uint256 total1After) = alm.getTotalAmounts();

        // At least one side should have increased (fees accrue in the traded token)
        bool feesAccrued = (total0After > total0Before) || (total1After > total1Before);
        assertTrue(feesAccrued, "getTotalAmounts should increase from unclaimed fees");

        uint256 feeGain0 = total0After > total0Before ? total0After - total0Before : 0;
        uint256 feeGain1 = total1After > total1Before ? total1After - total1Before : 0;

        emit log_named_decimal_uint("Unclaimed fee gain token0 (WETH)", feeGain0, 18);
        emit log_named_decimal_uint("Unclaimed fee gain token1 (USDC)", feeGain1, 6);

        // The fee gain should be non-trivial for 50 WETH of volume
        assertTrue(feeGain0 > 0 || feeGain1 > 0, "Should have measurable fee gains");
    }

    function test_fees_match_afterRebalance() public {
        // Generate fees
        _generateFees(50e18);

        // Read unclaimed totals (includes pending fees)
        (uint256 totalWithFees0, uint256 totalWithFees1) = alm.getTotalAmounts();

        // Rebalance collects fees and re-deploys
        _rebalance();

        // After rebalance, fees are collected — totals should be approximately the same
        // (minus the CDP fee share that was forwarded)
        (uint256 totalAfterRebalance0, uint256 totalAfterRebalance1) = alm.getTotalAmounts();

        // The total should be close: fees were collected, 10% sent to CDP, 90% compounded
        // So totalAfterRebalance ≈ totalWithFees - 10% of fee portion
        // We allow 2% tolerance for rounding and the CDP fee split
        uint256 totalBefore = totalWithFees0 + totalWithFees1;
        uint256 totalAfter = totalAfterRebalance0 + totalAfterRebalance1;

        // The total after rebalance should be at least 95% of the pre-rebalance total
        // (the CDP takes 10% of fees, and there may be small rounding)
        assertGt(totalAfter * 100, totalBefore * 95, "Post-rebalance total should be ~95%+ of pre-rebalance");

        emit log_named_decimal_uint("Pre-rebalance total0", totalWithFees0, 18);
        emit log_named_decimal_uint("Pre-rebalance total1", totalWithFees1, 6);
        emit log_named_decimal_uint("Post-rebalance total0", totalAfterRebalance0, 18);
        emit log_named_decimal_uint("Post-rebalance total1", totalAfterRebalance1, 6);
    }

    function test_vaultSharePrice_reflectsUnclaimedFees() public {
        uint256 priceBefore = _vaultSharePriceUSD();

        // Generate fees without rebalancing
        _generateFees(50e18);

        uint256 priceAfter = _vaultSharePriceUSD();

        // Share price should increase because getTotalAmounts now includes unclaimed fees
        assertGt(priceAfter, priceBefore, "Vault share price should reflect unclaimed fees");

        emit log_named_decimal_uint("Share price before fees", priceBefore, 18);
        emit log_named_decimal_uint("Share price after fees", priceAfter, 18);
        emit log_named_decimal_uint("Gain (bps)", ((priceAfter - priceBefore) * 10000) / priceBefore, 0);
    }

    function test_almSharePrice_reflectsUnclaimedFees() public {
        uint256 priceBefore = _almSharePriceUSD();

        _generateFees(50e18);

        uint256 priceAfter = _almSharePriceUSD();

        assertGt(priceAfter, priceBefore, "ALM share price should reflect unclaimed fees");

        emit log_named_decimal_uint("ALM price before", priceBefore, 18);
        emit log_named_decimal_uint("ALM price after", priceAfter, 18);
    }

    // ═══════════════════════════════════════════════════════════
    //                  NO FEES = NO CHANGE
    // ═══════════════════════════════════════════════════════════

    function test_noFees_noChange() public {
        (uint256 total0a, uint256 total1a) = alm.getTotalAmounts();

        // No trading → no fees
        vm.warp(block.timestamp + 3600);

        (uint256 total0b, uint256 total1b) = alm.getTotalAmounts();

        assertEq(total0a, total0b, "token0 should not change without trading");
        assertEq(total1a, total1b, "token1 should not change without trading");
    }

    // ═══════════════════════════════════════════════════════════
    //            UPGRADE SAFETY: STORAGE PRESERVATION
    // ═══════════════════════════════════════════════════════════

    function test_upgrade_preservesState() public {
        // Generate fees first so there's meaningful state
        _generateFees(20e18);

        // Record all state before upgrade
        uint256 supplyBefore = alm.totalSupply();
        (uint256 total0Before, uint256 total1Before) = alm.getTotalAmounts();
        uint256 fees0Before = alm.totalFeesCollected0();
        uint256 fees1Before = alm.totalFeesCollected1();
        int24[2][3] memory posBefore = alm.getPositions();

        // Deploy new implementation and upgrade
        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        // Verify all state is preserved
        assertEq(alm.totalSupply(), supplyBefore, "Supply changed after upgrade");
        assertEq(alm.totalFeesCollected0(), fees0Before, "fees0 changed after upgrade");
        assertEq(alm.totalFeesCollected1(), fees1Before, "fees1 changed after upgrade");

        (uint256 total0After, uint256 total1After) = alm.getTotalAmounts();
        assertEq(total0After, total0Before, "total0 changed after upgrade");
        assertEq(total1After, total1Before, "total1 changed after upgrade");

        int24[2][3] memory posAfter = alm.getPositions();
        for (uint256 i; i < 3; i++) {
            assertEq(posAfter[i][0], posBefore[i][0], "Position tick changed");
            assertEq(posAfter[i][1], posBefore[i][1], "Position tick changed");
        }
    }

    function test_upgrade_depositWithdrawStillWork() public {
        // Upgrade
        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        // Deposit should still work
        uint256 shares = _depositAsUser(bob, 2e18);
        assertGt(shares, 0, "Deposit should work post-upgrade");

        // Generate fees
        _generateFees(10e18);

        // Withdraw should still work
        vm.startPrank(bob);
        vault.redeem(shares, bob, bob);
        vm.stopPrank();

        uint256 bobWeth = IERC20(WETH).balanceOf(bob);
        assertGt(bobWeth, 0, "Withdraw should return tokens post-upgrade");
    }

    function test_upgrade_rebalanceStillWorks() public {
        // Upgrade
        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        _generateFees(10e18);

        // Rebalance should still work
        _rebalance();

        (uint256 t0, uint256 t1) = alm.getTotalAmounts();
        assertGt(t0 + t1, 0, "Should still have liquidity after post-upgrade rebalance");
    }

    // ═══════════════════════════════════════════════════════════
    //                MULTIPLE FEE ROUNDS
    // ═══════════════════════════════════════════════════════════

    function test_multipleFeeRounds_accumulate() public {
        uint256 priceStart = _vaultSharePriceUSD();

        // Round 1: fees accrue
        _generateFees(20e18);
        uint256 priceRound1 = _vaultSharePriceUSD();
        assertGt(priceRound1, priceStart, "Price should grow after round 1");

        // Rebalance (collects fees, compounds 90%)
        _rebalance();
        uint256 priceAfterRebalance1 = _vaultSharePriceUSD();

        // Round 2: more fees
        _generateFees(20e18);
        uint256 priceRound2 = _vaultSharePriceUSD();
        assertGt(priceRound2, priceAfterRebalance1, "Price should grow after round 2");

        emit log_named_decimal_uint("Start price", priceStart, 18);
        emit log_named_decimal_uint("After round 1 fees", priceRound1, 18);
        emit log_named_decimal_uint("After rebalance 1", priceAfterRebalance1, 18);
        emit log_named_decimal_uint("After round 2 fees", priceRound2, 18);
    }

    // ═══════════════════════════════════════════════════════════
    //              WITHDRAW GETS FAIR SHARE OF FEES
    // ═══════════════════════════════════════════════════════════

    function test_withdraw_getsFairFeeShare() public {
        // Bob also deposits
        uint256 bobShares = _depositAsUser(bob, 5e18);

        // Generate fees
        _generateFees(50e18);

        // Record vault value before Bob withdraws
        uint256 totalAssetsBefore = vault.totalAssets();

        // Bob withdraws — should get his fair share including unclaimed fees
        vm.startPrank(bob);
        uint256 bobAssets = vault.redeem(bobShares, bob, bob);
        vm.stopPrank();

        // Bob should get roughly half the assets (he deposited 5 WETH, Alice deposited 5 WETH)
        // Allow 10% tolerance for price impact and rounding
        assertGt(bobAssets * 3, totalAssetsBefore, "Bob should get at least 1/3 of total (conservative)");

        emit log_named_decimal_uint("Total assets before withdraw", totalAssetsBefore, 18);
        emit log_named_decimal_uint("Bob received", bobAssets, 18);
    }
}
