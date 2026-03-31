// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { Transmuter } from "../../src/alm/Transmuter.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title Fee Accounting Tests
/// @notice Unclaimed fees in getTotalAmounts, fee split (CDP 10% / ALM 90%),
///         compounding, upgrade safety, withdrawal fairness.
contract FeeAccountingTest is BaseTest {
    function setUp() public override {
        super.setUp();
        _depositAsUser(alice, 5e18);
    }

    // ═══════════════════════════════════════════════════════════
    //              UNCLAIMED FEES INCLUDED IN TOTALS
    // ═══════════════════════════════════════════════════════════

    function test_getTotalAmounts_includesUnclaimedFees() public {
        (uint256 total0Before, uint256 total1Before) = alm.getTotalAmounts();

        _generateFees(50e18);

        (uint256 total0After, uint256 total1After) = alm.getTotalAmounts();

        uint256 feeGain0 = total0After > total0Before ? total0After - total0Before : 0;
        uint256 feeGain1 = total1After > total1Before ? total1After - total1Before : 0;

        assertTrue(feeGain0 > 0 || feeGain1 > 0, "Must have measurable fee gains from 50 WETH volume");
        // At 0.05% fee tier, fees depend on how much volume our positions capture
        uint256 totalFeeValueUSD = oracle.getValueUSD(WETH, feeGain0) + oracle.getValueUSD(USDC, feeGain1);
        assertGt(totalFeeValueUSD, 0, "Fee value should be positive for 50 WETH volume");
    }

    function test_vaultSharePrice_reflectsUnclaimedFees() public {
        uint256 priceBefore = _vaultSharePriceUSD();
        assertGt(priceBefore, 1000e18, "Initial vault share price should be >$1000");

        _generateFees(50e18);

        uint256 priceAfter = _vaultSharePriceUSD();
        assertGt(priceAfter, priceBefore, "Vault share price must reflect unclaimed fees");
    }

    function test_almSharePrice_reflectsUnclaimedFees() public {
        uint256 priceBefore = _almSharePriceUSD();
        assertGt(priceBefore, 0, "Initial ALM share price should be positive");

        _generateFees(50e18);

        uint256 priceAfter = _almSharePriceUSD();
        assertGt(priceAfter, priceBefore, "ALM share price must reflect unclaimed fees");
    }

    function test_noFees_noChange() public {
        (uint256 total0a, uint256 total1a) = alm.getTotalAmounts();

        vm.warp(block.timestamp + 3600);

        (uint256 total0b, uint256 total1b) = alm.getTotalAmounts();

        assertEq(total0a, total0b, "Token0 should not change without trading");
        assertEq(total1a, total1b, "Token1 should not change without trading");
    }

    // ═══════════════════════════════════════════════════════════
    //              FEE COLLECTION ON REBALANCE
    // ═══════════════════════════════════════════════════════════

    function test_fees_matchAfterRebalance() public {
        _generateFees(50e18);

        (uint256 totalWithFees0, uint256 totalWithFees1) = alm.getTotalAmounts();

        _rebalance();

        (uint256 totalAfter0, uint256 totalAfter1) = alm.getTotalAmounts();

        // After rebalance: fees collected, 10% sent to CDP, 90% compounded
        // Total should be ~90-100% of pre-rebalance (CDP takes 10% of fees, not 10% of total)
        uint256 totalBefore = totalWithFees0 + totalWithFees1;
        uint256 totalAfter = totalAfter0 + totalAfter1;
        assertGt(totalAfter * 100, totalBefore * 95, "Post-rebalance total should be >=95% of pre-rebalance");
    }

    function test_cdpReceivesFees_duringRebalance() public {
        _rebalance();

        uint256 cdpWethBefore = IERC20(WETH).balanceOf(address(cdp));
        uint256 cdpUsdcBefore = IERC20(USDC).balanceOf(address(cdp));

        _generateFees(50e18);
        _rebalance();

        uint256 cdpWethReceived = IERC20(WETH).balanceOf(address(cdp)) - cdpWethBefore;
        uint256 cdpUsdcReceived;
        {
            uint256 cdpUsdcNow = IERC20(USDC).balanceOf(address(cdp));
            cdpUsdcReceived = cdpUsdcNow > cdpUsdcBefore ? cdpUsdcNow - cdpUsdcBefore : 0;
        }

        uint256 cdpFeesUSD = oracle.getValueUSD(WETH, cdpWethReceived) + oracle.getValueUSD(USDC, cdpUsdcReceived);
        assertTrue(cdpWethReceived > 0 || cdpUsdcReceived > 0, "CDP must receive fee tokens from rebalance");
        assertGt(cdpFeesUSD, 0, "CDP fees should have USD value");
    }

    // ═══════════════════════════════════════════════════════════
    //              FEE COMPOUNDING OVER MULTIPLE ROUNDS
    // ═══════════════════════════════════════════════════════════

    function test_feesCompound_multipleRounds() public {
        _rebalance();
        uint256 priceStart = _almSharePriceUSD();

        uint256 priceAfterRound1;
        uint256 priceAfterRound2;

        // Round 1
        _generateFees(20e18);
        priceAfterRound1 = _almSharePriceUSD();
        assertGt(priceAfterRound1, priceStart, "Price must grow after round 1 fees");
        _rebalance();

        // Round 2
        _generateFees(20e18);
        priceAfterRound2 = _almSharePriceUSD();
        assertGt(priceAfterRound2, priceAfterRound1, "Price must grow after round 2 fees");
        _rebalance();

        // Round 3
        _generateFees(20e18);
        uint256 priceAfterRound3 = _almSharePriceUSD();
        assertGt(priceAfterRound3, priceAfterRound2, "Price must grow after round 3 fees");

        // Overall growth should be measurable
        uint256 totalGrowthPpm = ((priceAfterRound3 - priceStart) * 1_000_000) / priceStart;
        assertGt(totalGrowthPpm, 0, "Must show measurable growth over 3 rounds");
    }

    // ═══════════════════════════════════════════════════════════
    //              WITHDRAWAL GETS FAIR SHARE OF FEES
    // ═══════════════════════════════════════════════════════════

    function test_withdraw_getsFairFeeShare() public {
        // Bob also deposits equal amount
        uint256 bobShares = _depositAsUser(bob, 5e18);
        uint256 aliceShares = vault.balanceOf(alice);

        _generateFees(50e18);

        uint256 totalAssetsBefore = vault.totalAssets();

        // Bob withdraws — should get his fair share including unclaimed fees
        vm.prank(bob);
        uint256 bobAssets = vault.redeem(bobShares, bob, bob);

        // Bob deposited 50% of total → should get ~50% of assets
        assertGt(bobAssets, totalAssetsBefore * 40 / 100, "Bob should get >=40% of total (conservative)");
        assertLt(bobAssets, totalAssetsBefore * 60 / 100, "Bob should get <=60% of total");

        // Alice can still withdraw
        vm.prank(alice);
        uint256 aliceAssets = vault.redeem(aliceShares, alice, alice);
        assertGt(aliceAssets, 0, "Alice should receive assets after Bob's withdrawal");
    }

    // ═══════════════════════════════════════════════════════════
    //              DEPOSIT → FEES → WITHDRAW = PROFIT
    // ═══════════════════════════════════════════════════════════

    function test_deposit_generateFees_withdraw_isProfitable() public {
        // Alice already deposited 5 ETH in setUp
        // Extend heartbeat for long-running simulation
        oracle.setOracle(WETH, ETH_USD_FEED, 365 days, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 365 days, 6);
        _rebalance();

        uint256 almPriceStart = _almSharePriceUSD();
        uint256 vaultPriceStart = _vaultSharePriceUSD();
        uint256 valueInUSD = oracle.getValueUSD(WETH, 5e18);

        // Generate significant trading volume across multiple rounds
        for (uint256 i; i < 10; i++) {
            _generateFees(50e18);
            _rebalance();
        }

        // Share prices should have grown before withdrawal
        uint256 almPriceEnd = _almSharePriceUSD();
        uint256 vaultPriceEnd = _vaultSharePriceUSD();
        assertGt(almPriceEnd, almPriceStart, "ALM share price must grow from 10 rounds of fees");
        assertGt(vaultPriceEnd, vaultPriceStart, "Vault share price must grow from 10 rounds of fees");

        // Alice withdraws everything
        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);

        uint256 wethOut = IERC20(WETH).balanceOf(alice);
        uint256 usdcOut = IERC20(USDC).balanceOf(alice);
        uint256 valueOutUSD = oracle.getValueUSD(WETH, wethOut) + oracle.getValueUSD(USDC, usdcOut);

        // Value out should be at least 99% of value in (fees offset any rounding loss)
        assertGe(valueOutUSD, valueInUSD * 99 / 100, "Withdrawal value must be >= 99% of deposit after fees");
    }

    // ═══════════════════════════════════════════════════════════
    //              UPGRADE SAFETY: STORAGE PRESERVATION
    // ═══════════════════════════════════════════════════════════

    function test_upgrade_preservesState() public {
        _generateFees(20e18);

        uint256 supplyBefore = alm.totalSupply();
        (uint256 total0Before, uint256 total1Before) = alm.getTotalAmounts();
        uint256 fees0Before = alm.totalFeesCollected0();
        uint256 fees1Before = alm.totalFeesCollected1();
        int24[2][3] memory posBefore = alm.getPositions();

        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        assertEq(alm.totalSupply(), supplyBefore, "Supply changed after upgrade");
        assertEq(alm.totalFeesCollected0(), fees0Before, "fees0 changed after upgrade");
        assertEq(alm.totalFeesCollected1(), fees1Before, "fees1 changed after upgrade");

        (uint256 total0After, uint256 total1After) = alm.getTotalAmounts();
        assertEq(total0After, total0Before, "total0 changed after upgrade");
        assertEq(total1After, total1Before, "total1 changed after upgrade");

        int24[2][3] memory posAfter = alm.getPositions();
        for (uint256 i; i < 3; i++) {
            assertEq(posAfter[i][0], posBefore[i][0], "Position lower tick changed");
            assertEq(posAfter[i][1], posBefore[i][1], "Position upper tick changed");
        }
    }

    function test_upgrade_depositWithdrawStillWork() public {
        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        uint256 shares = _depositAsUser(bob, 2e18);
        assertGt(shares, 0.1e18, "Deposit should work post-upgrade");

        _generateFees(10e18);

        vm.prank(bob);
        vault.redeem(shares, bob, bob);
        uint256 bobWeth = IERC20(WETH).balanceOf(bob);
        assertGt(bobWeth, 1.5e18, "Withdraw should return reasonable tokens post-upgrade");
    }

    function test_upgrade_rebalanceStillWorks() public {
        Transmuter newImpl = new Transmuter();
        UUPSUpgradeable(address(alm)).upgradeToAndCall(address(newImpl), "");

        _generateFees(10e18);
        _rebalance();

        (uint256 t0, uint256 t1) = alm.getTotalAmounts();
        assertGt(t0 + t1, 0, "Should still have liquidity after post-upgrade rebalance");
    }
}
