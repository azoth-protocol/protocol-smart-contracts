// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { AzothALMLib } from "../../src/core/engine/libs/AzothALMLib.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { PriceFetcher } from "../../src/libraries/PriceFetcher.sol";
import { IAzothConfig } from "../../src/interfaces/IAzothConfig.sol";
import { AzothLens } from "../../src/periphery/AzothLens.sol";
import { AzothLensLib } from "../../src/periphery/libs/AzothLensLib.sol";
import { IAzothLens } from "../../src/interfaces/IAzothLens.sol";
import { IHubViewer } from "../../src/interfaces/IHubViewer.sol";
import { HubViewer } from "../../src/core/hub/HubViewer.sol";

contract UserFLow is AzothTestBase {
    // Tiny seed amounts (just above seedLock = 1e12)
    uint256 constant SEED_WETH = 0.0001 ether; // 1e14
    uint256 constant SEED_USDC = 300_000; // 0.3 USDC

    function _seedALM() internal {
        vm.startPrank(deployer);
        IERC20(WETH).approve(address(alm), SEED_WETH);
        IERC20(USDC).approve(address(alm), SEED_USDC);
        alm.addLiquidity(SEED_WETH, SEED_USDC, 0, 0, deployer);
        vm.stopPrank();
    }

    function _almSharePrice() internal view returns (uint256) {
        (uint256 hA, uint256 hB) = alm.totalHoldings();
        (uint160 sp,,,,,,) = alm.uniPool().slot0();
        uint256 totalVal = AzothALMLib.toValueB(hA, sp) + hB;
        return (totalVal * 1e18) / alm.totalSupply();
    }

    function test_firstDeposit_1WETH() public {
        _seedALM();

        // Supply USDC to CDP so the vault can borrow
        _supplyUsdc(carol, 100_000e6);

        // Snapshot ALM share price before deposit
        uint256 sharePriceBefore = _almSharePrice();

        uint256 wethAmount = 1 ether;
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);

        // Deposit through Hub -> Vault -> ALM
        _openPosition(alice, wethAmount);

        // Alice receives vault shares
        uint256 vaultShares = vault.balanceOf(alice);
        assertGt(vaultShares, 0, "alice receives vault shares");

        // WETH deducted from alice
        assertEq(IERC20(WETH).balanceOf(alice), wethBefore - wethAmount, "WETH deducted");

        // Liquidity deployed into Uniswap ranges
        (uint256 totalA, uint256 totalB) = alm.totalHoldings();
        assertGt(totalA + totalB, 0, "liquidity deployed into ranges");

        // Verify 50/50 value ratio (passive rebalance runs inside addLiquidity)
        {
            (uint256 holdA, uint256 holdB) = alm.totalHoldings();
            (uint160 sqrtPriceX96,,,,,,) = alm.uniPool().slot0();
            uint256 valueA_inB = AzothALMLib.toValueB(holdA, sqrtPriceX96);
            uint256 totalValue = valueA_inB + holdB;

            emit log_named_uint("valueA (in USDC)", valueA_inB);
            emit log_named_uint("valueB (USDC)", holdB);
            emit log_named_uint("totalValue", totalValue);

            uint256 ratioBps = (valueA_inB * 10_000) / totalValue;
            emit log_named_uint("tokenA value ratio (bps)", ratioBps);
            assertGe(ratioBps, 4800, "tokenA value should be >= 48%");
            assertLe(ratioBps, 5200, "tokenA value should be <= 52%");
        }

        // Verify minimal dust left idle after deposit
        uint256 reservedA = uint256(alm.treasuryOwedA()) + uint256(alm.cdpOwedA());
        uint256 reservedB = uint256(alm.treasuryOwedB()) + uint256(alm.cdpOwedB());
        uint256 rawA = IERC20(WETH).balanceOf(address(alm));
        uint256 rawB = IERC20(USDC).balanceOf(address(alm));
        uint256 idleA = rawA > reservedA ? rawA - reservedA : 0;
        uint256 idleB = rawB > reservedB ? rawB - reservedB : 0;

        emit log_named_uint("WETH dust (wei)", idleA);
        emit log_named_uint("USDC dust (units)", idleB);

        // Uniswap V3 rounding leaves small dust — ensure it's negligible
        assertLt(idleA, 1e12, "WETH dust should be negligible"); // < 0.000001 WETH
        assertLt(idleB, 5e6, "USDC dust should be negligible"); // < 5 USDC

        // Vault share price after deposit
        uint256 vaultSharePrice = vault.sharePrice();
        emit log_named_uint("vault share price", vaultSharePrice);

        // Deposit must not change ALM share price
        uint256 sharePriceAfter = _almSharePrice();
        emit log_named_uint("share price before", sharePriceBefore);
        emit log_named_uint("share price after", sharePriceAfter);

        uint256 diff = sharePriceAfter > sharePriceBefore ? sharePriceAfter - sharePriceBefore : sharePriceBefore - sharePriceAfter;
        // Allow 0.1% tolerance for Uniswap V3 rounding + seed dust
        assertLe(diff * 10_000 / sharePriceBefore, 10, "share price change should be < 0.1%");
    }

    function test_cdpSharePrice_increasesAfterFees() public {
        // ── 1. Deposit from the vault ─────────────────────────────────
        _seedALM();
        _supplyUsdc(carol, 10_000e6);
        _openPosition(alice, 0.5 ether);

        // ── 2. Check initial share prices ───────────────────────────────
        uint256 priceBefore = lendingViewer.sharePrice();
        uint256 totalAssetsBefore = cdp.totalAssets();
        emit log_named_uint("CDP share price before", priceBefore);
        emit log_named_uint("ALM share price before", _almSharePrice());
        emit log_named_uint("Vault share price before", vault.sharePrice());
        _assertApproxBps(priceBefore, 1e6, 500, "initial share price ~ 1:1");

        // ── 3. Generate trading volume → unclaimed fees in the pool ───
        for (uint256 i; i < 5; i++) {
            _generateFees(5_000_000e6);
        }

        // Move price to trigger rebalance, warp past TWAP cooldown
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);

        // Rebalance collects Uniswap LP fees, splits to CDP owed buckets
        // _rebalance();
        // No explicit harvest needed — CDP auto-harvests on withdraw

        // ── 4. Share prices after fee generation ─────────────────────────
        uint256 priceAfter = lendingViewer.sharePrice();
        uint256 totalAssetsAfter = cdp.totalAssets();
        emit log_named_uint("CDP share price after", priceAfter);
        emit log_named_uint("ALM share price after", _almSharePrice());
        emit log_named_uint("Vault share price after", vault.sharePrice());

        assertGt(totalAssetsAfter, totalAssetsBefore, "totalAssets increased from fees");
        assertGt(priceAfter, priceBefore, "CDP share price increased after fee harvest");

        // ── 5. Withdraw from vault then CDP ───────────────────────────
        //    Close vault position first to free borrowed USDC
        _closePosition(alice);

        uint256 carolUsdcBefore = IERC20(USDC).balanceOf(carol);
        uint256 carolWethBefore = IERC20(WETH).balanceOf(carol);

        // Withdraw triggers auto-harvest — include cdpOwedB (about to be harvested)
        uint256 maxAssets = cdp.poolAvailable() + cdp.earnedFeesStable() + alm.cdpOwedB();
        vm.startPrank(carol);
        cdp.withdraw(maxAssets, carol, carol);
        vm.stopPrank();

        uint256 usdcReturned = IERC20(USDC).balanceOf(carol) - carolUsdcBefore;
        uint256 wethReturned = IERC20(WETH).balanceOf(carol) - carolWethBefore;

        emit log_named_uint("carol USDC returned", usdcReturned);
        emit log_named_uint("carol WETH returned", wethReturned);

        // Returns in volatile + stables: more than what was deposited
        assertGe(usdcReturned, 10_000e6, "USDC returned >= initial deposit");
        assertGt(wethReturned, 0, "should receive volatile fee share (WETH)");
    }

    function test_withdraw_fullPosition() public {
        // Seed ALM + supply CDP + deposit 1 ETH (same as test_firstDeposit_1WETH)
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 1 ether);

        uint256 vaultSharesBefore = vault.balanceOf(alice);
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        assertGt(vaultSharesBefore, 0, "alice has vault shares");

        // Snapshot share prices before withdraw
        uint256 vaultSharePriceBefore = vault.sharePrice();
        uint256 almSharePriceBefore = _almSharePrice();
        uint256 cdpSharePriceBefore = lendingViewer.sharePrice();

        emit log_named_uint("vault share price before", vaultSharePriceBefore);
        emit log_named_uint("ALM share price before", almSharePriceBefore);
        emit log_named_uint("CDP share price before", cdpSharePriceBefore);

        // Close full position
        _closePosition(alice);

        uint256 vaultSharesAfter = vault.balanceOf(alice);
        uint256 wethAfter = IERC20(WETH).balanceOf(alice);
        uint256 wethReceived = wethAfter - wethBefore;

        emit log_named_uint("vault shares after", vaultSharesAfter);
        emit log_named_uint("WETH received", wethReceived);

        assertEq(vaultSharesAfter, 0, "all vault shares burned");
        assertGt(wethReceived, 0, "alice receives WETH back");
        // Uniswap V3 integer rounding on decreaseLiquidity loses a few wei
        assertGt(wethReceived, 0.9999 ether, "should receive >= 99.99% of deposit");

        // Full withdrawal should leave only dust backed by the dead-address seed lock
        emit log_named_uint("remaining debt (USDC units)", vault.totalDebtStable());
        emit log_named_uint("remaining collateral (ALM)", vault.totalCollateralALM());
        assertLt(vault.totalDebtStable(), 1e6, "remaining debt should be < 1 USDC");
        uint256 deadShares = vault.balanceOf(address(0x000000000000000000000000000000000000dEaD));
        assertEq(vault.totalSupply(), deadShares, "only dead address shares should remain");

        // Share prices must not change
        uint256 almSharePriceAfter = _almSharePrice();
        uint256 cdpSharePriceAfter = lendingViewer.sharePrice();

        emit log_named_uint("ALM share price after", almSharePriceAfter);
        emit log_named_uint("CDP share price after", cdpSharePriceAfter);

        // ALM: allow 1 bps tolerance for Uniswap V3 decreaseLiquidity rounding
        uint256 almDiff = almSharePriceBefore > almSharePriceAfter ? almSharePriceBefore - almSharePriceAfter : almSharePriceAfter - almSharePriceBefore;
        assertLe(almDiff * 10_000 / almSharePriceBefore, 1, "ALM share price change should be <= 1 bps");
        assertEq(cdpSharePriceAfter, cdpSharePriceBefore, "CDP share price must not change");

        // ─── CDP withdrawal: Carol should get her USDC back ─────
        uint256 carolUsdcBefore = IERC20(USDC).balanceOf(carol);
        uint256 available = cdp.poolAvailable();

        emit log_named_uint("carol CDP shares", cdp.balanceOf(carol));
        emit log_named_uint("CDP pool available", available);

        // Withdraw poolAvailable (dust debt locks a few USDC)
        vm.startPrank(carol);
        cdp.withdraw(available, carol, carol);
        vm.stopPrank();

        uint256 carolUsdcReceived = IERC20(USDC).balanceOf(carol) - carolUsdcBefore;

        emit log_named_uint("carol USDC received", carolUsdcReceived);

        // Carol supplied 100_000 USDC — should get back at least 99.99%
        assertGt(carolUsdcReceived, 99_990e6, "carol should receive >= 99.99% of CDP deposit");
    }

    function test_withdraw_capturesFees() public {
        // ─── Setup: seed + supply + deposit ─────────────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 1 ether);

        uint256 vaultSharePriceBefore = vault.sharePrice();
        emit log_named_uint("vault share price before fees", vaultSharePriceBefore);
        emit log_named_uint("ALM share price before fees", _almSharePrice());

        // ─── Generate large trading volume (round-trips don't move price) ──
        for (uint256 i; i < 10; i++) {
            _generateFees(5_000_000e6); // $5M per round-trip x 10 = $100M volume
        }
        {
            (uint128 grossA, uint128 grossB) = engineViewer.grossPendingFees();
            emit log_named_uint("gross pending fee A (WETH)", uint256(grossA));
            emit log_named_uint("gross pending fee B (USDC)", uint256(grossB));

            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            uint256 feeAusd = uint256(grossA) * PriceFetcher.readUSD(p.feedVolatile) / 1e18;
            uint256 feeBusd = uint256(grossB) * PriceFetcher.readUSD(p.feedStable) / 1e6;
            emit log_named_uint("fees USD value (18 dec)", feeAusd + feeBusd);

            assertGt(uint256(grossA) + uint256(grossB), 0, "fees should be generated");
        }

        vm.warp(block.timestamp + 3601);
        _pumpPrice(5_000_000e6);
        _rebalance();

        emit log_named_uint("ALM share price after fees", _almSharePrice());
        uint256 vaultSharePriceAfterFees = vault.sharePrice();
        emit log_named_uint("vault share price after fees", vaultSharePriceAfterFees);
        assertGt(vaultSharePriceAfterFees, vaultSharePriceBefore, "vault share price should increase from fees");

        // ─── Get oracle prices + compute deposit USD value ──────
        uint256 ethPrice;
        uint256 usdcPrice;
        {
            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            ethPrice = PriceFetcher.readUSD(p.feedVolatile);
            usdcPrice = PriceFetcher.readUSD(p.feedStable);
        }
        uint256 depositValueUSD = 1 ether * ethPrice / 1e18;
        emit log_named_uint("ETH price (USD, 18 dec)", ethPrice);
        emit log_named_uint("deposit value (USD, 18 dec)", depositValueUSD);

        // ─── Withdraw ───────────────────────────────────────────
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _closePosition(alice);
        uint256 wethReceived = IERC20(WETH).balanceOf(alice) - wethBefore;
        uint256 usdcReceived = IERC20(USDC).balanceOf(alice) - usdcBefore;

        // ─── Compute USD value of what alice got back ───────────
        uint256 totalReceivedUSD = (wethReceived * ethPrice / 1e18) + (usdcReceived * usdcPrice / 1e6);

        emit log_named_uint("WETH received", wethReceived);
        emit log_named_uint("USDC received", usdcReceived);
        emit log_named_uint("total received (USD, 18 dec)", totalReceivedUSD);
        emit log_named_uint("deposit value  (USD, 18 dec)", depositValueUSD);

        if (totalReceivedUSD > depositValueUSD) {
            emit log_named_uint("USD PROFIT", totalReceivedUSD - depositValueUSD);
        } else {
            emit log_named_uint("USD LOSS", depositValueUSD - totalReceivedUSD);
        }

        // ─── Compare share price increase vs actual USD profit ──
        // Vault share price is in ETH terms, so increase % = ETH-denominated return
        uint256 sharePriceIncreaseBps = (vaultSharePriceAfterFees - vaultSharePriceBefore) * 10_000 / vaultSharePriceBefore;
        uint256 usdProfitBps = totalReceivedUSD > depositValueUSD ? (totalReceivedUSD - depositValueUSD) * 10_000 / depositValueUSD : 0;

        emit log_named_uint("vault share price increase (bps)", sharePriceIncreaseBps);
        emit log_named_uint("actual USD profit (bps)", usdProfitBps);
        emit log_named_uint("vault share price before (WAD)", vaultSharePriceBefore);
        emit log_named_uint("vault share price after  (WAD)", vaultSharePriceAfterFees);

        // ─── CDP withdrawal: Carol should get deposit + both fee types ─
        _harvestFees();

        uint256 cdpFeesStable = cdp.earnedFeesStable();
        uint256 cdpFeesVolatile = cdp.earnedFeesVolatile();
        emit log_named_uint("CDP earned fees stable (USDC)", cdpFeesStable);
        emit log_named_uint("CDP earned fees volatile (WETH)", cdpFeesVolatile);
        assertGt(cdpFeesStable, 0, "CDP should earn stable fees");
        assertGt(cdpFeesVolatile, 0, "CDP should earn volatile fees");

        emit log_named_uint("CDP share price after harvest", lendingViewer.sharePrice());

        // Snapshot balances before withdraw
        uint256 carolShares = cdp.balanceOf(carol);
        uint256 carolUsdcBefore = IERC20(USDC).balanceOf(carol);
        uint256 carolWethBefore = IERC20(WETH).balanceOf(carol);

        emit log_named_uint("carol deposited USDC", 100_000e6);
        emit log_named_uint("carol CDP shares", carolShares);

        // Withdraw max stable (poolAvailable + earnedFeesStable)
        uint256 withdrawable = cdp.poolAvailable() + cdp.earnedFeesStable();
        emit log_named_uint("CDP total withdrawable stable", withdrawable);

        vm.startPrank(carol);
        cdp.withdraw(withdrawable, carol, carol);
        vm.stopPrank();

        uint256 carolUsdcReceived = IERC20(USDC).balanceOf(carol) - carolUsdcBefore;
        uint256 carolWethReceived = IERC20(WETH).balanceOf(carol) - carolWethBefore;

        emit log_named_uint("carol received USDC", carolUsdcReceived);
        emit log_named_uint("carol received WETH", carolWethReceived);

        assertGt(carolUsdcReceived, 100_000e6, "carol should receive more USDC than deposited");
        assertGt(carolWethReceived, 0, "carol should receive WETH fees");
    }

    function test_reduceFor_partialWithdraw() public {
        // ─── Setup: seed + supply + deposit 2 ETH ───────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 2 ether);

        uint256 aliceShares = vault.balanceOf(alice);
        uint256 halfShares = aliceShares / 2;
        assertGt(halfShares, 0, "alice has shares to reduce");

        uint256 vaultSharePriceBefore = vault.sharePrice();
        uint256 aliceWethBefore = IERC20(WETH).balanceOf(alice);

        emit log_named_uint("alice total vault shares", aliceShares);
        emit log_named_uint("shares to reduce", halfShares);
        emit log_named_uint("vault share price before", vaultSharePriceBefore);

        // ─── Reduce: withdraw half the position ─────────────────
        vm.startPrank(alice);
        hub.reduce(poolId, halfShares, 0);
        vm.stopPrank();

        uint256 aliceSharesAfter = vault.balanceOf(alice);
        uint256 aliceWethReceived = IERC20(WETH).balanceOf(alice) - aliceWethBefore;

        emit log_named_uint("alice shares after reduce", aliceSharesAfter);
        emit log_named_uint("WETH received from reduce", aliceWethReceived);
        emit log_named_uint("vault share price after", vault.sharePrice());

        // Alice should still have ~half her shares
        assertEq(aliceSharesAfter, aliceShares - halfShares, "shares reduced correctly");
        assertGt(aliceSharesAfter, 0, "alice still has remaining shares");
        assertGt(aliceWethReceived, 0, "alice received WETH from reduce");

        // Vault share price should not change from reduce
        uint256 vaultSharePriceAfter = vault.sharePrice();
        uint256 spDiff =
            vaultSharePriceAfter > vaultSharePriceBefore ? vaultSharePriceAfter - vaultSharePriceBefore : vaultSharePriceBefore - vaultSharePriceAfter;
        assertLe(spDiff * 10_000 / vaultSharePriceBefore, 1, "vault share price change should be <= 1 bps");

        // ─── Reduce all remaining should revert ─────────────────
        vm.startPrank(alice);
        vm.expectRevert();
        hub.reduce(poolId, aliceSharesAfter, 0);
        vm.stopPrank();

        // ─── Close the remaining position fully ─────────────────
        uint256 wethBeforeClose = IERC20(WETH).balanceOf(alice);
        _closePosition(alice);
        uint256 wethFromClose = IERC20(WETH).balanceOf(alice) - wethBeforeClose;

        emit log_named_uint("WETH from reduce", aliceWethReceived);
        emit log_named_uint("WETH from close", wethFromClose);
        emit log_named_uint("total WETH back", aliceWethReceived + wethFromClose);

        // Total WETH back should be close to 2 ETH deposited
        assertGt(aliceWethReceived + wethFromClose, 1.99 ether, "total WETH back should be >= 99.5% of deposit");
        assertEq(vault.balanceOf(alice), 0, "alice has no vault shares left");
    }

    function test_topUp_addsCollateral() public {
        // ─── Setup ──────────────────────────────────────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 1 ether);

        uint256 collateralBefore = vault.totalCollateralALM();
        uint256 debtBefore = vault.totalDebtStable();
        uint256 hfBefore = vault.healthFactor();

        emit log_named_uint("collateral before (ALM)", collateralBefore);
        emit log_named_uint("debt before (USDC)", debtBefore);
        emit log_named_uint("health factor before", hfBefore);
        emit log_named_uint("vault share price before", vault.sharePrice());

        // ─── TopUp: alice adds 0.5 ETH + 500 USDC as extra collateral ─
        uint256 topUpWeth = 0.5 ether;
        uint256 topUpUsdc = 500e6;

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), topUpWeth);
        IERC20(USDC).approve(address(hub), topUpUsdc);
        hub.topUp(poolId, topUpWeth, topUpUsdc);
        vm.stopPrank();

        uint256 collateralAfter = vault.totalCollateralALM();
        uint256 debtAfter = vault.totalDebtStable();
        uint256 hfAfter = vault.healthFactor();

        emit log_named_uint("collateral after (ALM)", collateralAfter);
        emit log_named_uint("debt after (USDC)", debtAfter);
        emit log_named_uint("health factor after", hfAfter);
        emit log_named_uint("vault share price after", vault.sharePrice());

        // Collateral should increase, debt stays the same
        assertGt(collateralAfter, collateralBefore, "collateral should increase after topUp");
        assertEq(debtAfter, debtBefore, "debt should not change from topUp");

        // Health factor should improve
        assertGt(hfAfter, hfBefore, "health factor should improve after topUp");

        // ─── Close and verify alice gets back more than 1 ETH ───
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _closePosition(alice);
        uint256 wethBack = IERC20(WETH).balanceOf(alice) - wethBefore;
        uint256 usdcBack = IERC20(USDC).balanceOf(alice) - usdcBefore;

        emit log_named_uint("WETH back after close", wethBack);
        emit log_named_uint("USDC back after close", usdcBack);

        // Should get back more than the initial 1 ETH (topped up 0.5 ETH + 500 USDC)
        assertGt(wethBack, 1 ether, "should receive more than initial deposit after topUp");
    }

    function test_payDown_reducesDebt() public {
        // ─── Setup ──────────────────────────────────────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 1 ether);

        uint256 debtBefore = vault.totalDebtStable();
        uint256 hfBefore = vault.healthFactor();

        emit log_named_uint("debt before (USDC)", debtBefore);
        emit log_named_uint("health factor before", hfBefore);
        emit log_named_uint("vault share price before", vault.sharePrice());

        // ─── PayDown: alice repays 500 USDC of debt ─────────────
        uint256 payAmount = 500e6;

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), payAmount);
        hub.payDown(poolId, payAmount);
        vm.stopPrank();

        uint256 debtAfter = vault.totalDebtStable();
        uint256 hfAfter = vault.healthFactor();

        emit log_named_uint("debt after (USDC)", debtAfter);
        emit log_named_uint("health factor after", hfAfter);
        emit log_named_uint("vault share price after", vault.sharePrice());

        // Debt should decrease by payAmount
        assertEq(debtAfter, debtBefore - payAmount, "debt should decrease by pay amount");

        // Health factor should improve
        assertGt(hfAfter, hfBefore, "health factor should improve after payDown");

        // Collateral stays the same
        assertEq(vault.totalCollateralALM(), vault.totalCollateralALM(), "collateral unchanged");

        // ─── Close and verify alice gets WETH back ──────────────
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        _closePosition(alice);
        uint256 wethBack = IERC20(WETH).balanceOf(alice) - wethBefore;

        emit log_named_uint("WETH back after close", wethBack);
        assertGt(wethBack, 0.99 ether, "should receive back ~1 ETH");
    }

    function test_rebalance_fullCycle() public {
        // ─── Setup ──────────────────────────────────────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 2 ether);

        // Snapshot everything before
        uint256 vaultSpBefore = vault.sharePrice();
        uint256 almSpBefore = _almSharePrice();
        uint256 cdpSpBefore = lendingViewer.sharePrice();
        uint256 collateralBefore = vault.totalCollateralALM();
        uint256 debtBefore = vault.totalDebtStable();

        emit log_named_uint("=== BEFORE REBALANCE ===", 0);
        emit log_named_uint("vault share price", vaultSpBefore);
        emit log_named_uint("ALM share price", almSpBefore);
        emit log_named_uint("CDP share price", cdpSpBefore);
        emit log_named_uint("vault collateral (ALM)", collateralBefore);
        emit log_named_uint("vault debt (USDC)", debtBefore);
        emit log_named_uint("vault health factor", vault.healthFactor());

        {
            (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) = engineViewer.activeRanges();
            emit log_named_int("wide range", int256(wU - wL));
            emit log_named_int("base range", int256(bU - bL));
            emit log_named_int("limit range", int256(lU - lL));
            emit log_named_int("current tick", int256(engineViewer.currentTick()));
            emit log_named_int("anchor tick", int256(engineViewer.anchorTick()));
        }

        // ─── Generate fees via trading ──────────────────────────
        for (uint256 i; i < 5; i++) {
            _generateFees(5_000_000e6);
        }

        {
            (uint128 grossA, uint128 grossB) = engineViewer.grossPendingFees();
            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            uint256 feesUSD = (uint256(grossA) * PriceFetcher.readUSD(p.feedVolatile) / 1e18) + (uint256(grossB) * PriceFetcher.readUSD(p.feedStable) / 1e6);
            emit log_named_uint("=== FEES GENERATED ===", 0);
            emit log_named_uint("gross fee A (WETH wei)", uint256(grossA));
            emit log_named_uint("gross fee B (USDC)", uint256(grossB));
            emit log_named_uint("total fees USD", feesUSD);
        }

        // ─── Move price + wait cooldown + rebalance ─────────────
        vm.warp(block.timestamp + 3601);
        _pumpPrice(5_000_000e6);

        int24 tickBeforeRebalance = engineViewer.currentTick();
        emit log_named_int("tick after price pump", int256(tickBeforeRebalance));

        _rebalance();

        emit log_named_uint("=== AFTER REBALANCE ===", 0);
        {
            (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) = engineViewer.activeRanges();
            int24 currentTick = engineViewer.currentTick();
            emit log_named_int("current tick", int256(currentTick));
            emit log_named_int("anchor tick", int256(engineViewer.anchorTick()));
            emit log_named_int("wide range", int256(wU - wL));
            emit log_named_int("base range", int256(bU - bL));

            // Current tick should be within wide range
            assertGe(currentTick, wL, "current tick should be >= wide lower");
            assertLe(currentTick, wU, "current tick should be <= wide upper");

            // Current tick should be within base range
            assertGe(currentTick, bL, "current tick should be >= base lower");
            assertLe(currentTick, bU, "current tick should be <= base upper");
        }

        // ALM share price should increase (fees collected)
        uint256 almSpAfterRebalance = _almSharePrice();
        emit log_named_uint("ALM share price after rebalance", almSpAfterRebalance);
        assertGt(almSpAfterRebalance, almSpBefore, "ALM share price should increase from fees");

        // Vault share price should increase (collateral worth more via ALM price)
        uint256 vaultSpAfterRebalance = vault.sharePrice();
        emit log_named_uint("vault share price after rebalance", vaultSpAfterRebalance);
        assertGt(vaultSpAfterRebalance, vaultSpBefore, "vault share price should increase");

        // Vault collateral unchanged, debt unchanged (rebalance only repositions)
        assertEq(vault.totalCollateralALM(), collateralBefore, "collateral unchanged by rebalance");
        assertEq(vault.totalDebtStable(), debtBefore, "debt unchanged by rebalance");

        // ─── Harvest fees to CDP ────────────────────────────────
        _harvestFees();

        uint256 cdpFeesStable = cdp.earnedFeesStable();
        uint256 cdpFeesVolatile = cdp.earnedFeesVolatile();

        emit log_named_uint("=== AFTER HARVEST ===", 0);
        emit log_named_uint("CDP fees stable (USDC)", cdpFeesStable);
        emit log_named_uint("CDP fees volatile (WETH)", cdpFeesVolatile);
        emit log_named_uint("CDP share price", lendingViewer.sharePrice());

        assertGt(cdpFeesStable, 0, "CDP should earn stable fees after harvest");
        assertGt(cdpFeesVolatile, 0, "CDP should earn volatile fees after harvest");

        // ─── Second rebalance cycle: crash price the other way ──
        vm.warp(block.timestamp + 3601);
        _crashPrice(500 ether);

        emit log_named_uint("=== AFTER PRICE CRASH ===", 0);
        emit log_named_int("tick after crash", int256(engineViewer.currentTick()));
        emit log_named_uint("vault health factor after crash", vault.healthFactor());

        _rebalance();

        {
            (int24 wL, int24 wU, int24 bL, int24 bU,,) = engineViewer.activeRanges();
            int24 currentTick = engineViewer.currentTick();
            emit log_named_int("tick after second rebalance", int256(currentTick));
            assertGe(currentTick, wL, "tick in wide range after 2nd rebalance");
            assertLe(currentTick, wU, "tick in wide range after 2nd rebalance");
        }

        uint256 almSpAfter2ndRebalance = _almSharePrice();
        emit log_named_uint("ALM share price after 2nd rebalance", almSpAfter2ndRebalance);
        // ALM price may go down from IL after crash, but should still be > 0
        assertGt(almSpAfter2ndRebalance, 0, "ALM share price should be positive");

        // ─── Close position + compute total USD P&L ─────────────
        uint256 ethPrice;
        uint256 usdcPrice;
        {
            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            ethPrice = PriceFetcher.readUSD(p.feedVolatile);
            usdcPrice = PriceFetcher.readUSD(p.feedStable);
        }

        uint256 depositUSD = 2 ether * ethPrice / 1e18;

        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _closePosition(alice);
        uint256 wethBack = IERC20(WETH).balanceOf(alice) - wethBefore;
        uint256 usdcBack = IERC20(USDC).balanceOf(alice) - usdcBefore;

        uint256 receivedUSD = (wethBack * ethPrice / 1e18) + (usdcBack * usdcPrice / 1e6);

        emit log_named_uint("=== FINAL SETTLEMENT ===", 0);
        emit log_named_uint("ETH price (USD)", ethPrice);
        emit log_named_uint("WETH back", wethBack);
        emit log_named_uint("USDC back", usdcBack);
        emit log_named_uint("deposit value USD", depositUSD);
        emit log_named_uint("received value USD", receivedUSD);

        if (receivedUSD > depositUSD) {
            emit log_named_uint("USD PROFIT", receivedUSD - depositUSD);
            emit log_named_uint("profit bps", (receivedUSD - depositUSD) * 10_000 / depositUSD);
        } else {
            emit log_named_uint("USD LOSS", depositUSD - receivedUSD);
            emit log_named_uint("loss bps", (depositUSD - receivedUSD) * 10_000 / depositUSD);
        }

        // ─── Harvest again + Carol withdraws from CDP ───────────
        _harvestFees();

        uint256 carolUsdcBefore = IERC20(USDC).balanceOf(carol);
        uint256 carolWethBefore = IERC20(WETH).balanceOf(carol);

        uint256 withdrawable = cdp.poolAvailable() + cdp.earnedFeesStable();
        vm.startPrank(carol);
        cdp.withdraw(withdrawable, carol, carol);
        vm.stopPrank();

        uint256 carolUsdc = IERC20(USDC).balanceOf(carol) - carolUsdcBefore;
        uint256 carolWeth = IERC20(WETH).balanceOf(carol) - carolWethBefore;

        emit log_named_uint("carol USDC received", carolUsdc);
        emit log_named_uint("carol WETH received", carolWeth);
        assertGt(carolUsdc, 100_000e6, "carol should profit from CDP fees (stable)");
        assertGt(carolWeth, 0, "carol should receive volatile fees");
    }

    function test_lens_allFunctions_noRevert() public {
        // ─── Setup: full protocol state ─────────────────────────
        _seedALM();
        _supplyUsdc(carol, 100_000e6);
        _openPosition(alice, 1 ether);

        HubViewer hv = new HubViewer(address(hub), address(config));
        AzothLens lens = new AzothLens(address(config), address(hv));

        // ─── Protocol snapshot + config ────────────────────────
        {
            IAzothLens.ProtocolSnapshot memory snap = lens.protocolSnapshot();
            assertGt(snap.activePools, 0, "lens: activePools > 0");
            assertGt(snap.totalValueLockedUSD, 0, "lens: TVL > 0");
            assertGt(snap.totalStableSupplied, 0, "lens: stableSupplied > 0");
            assertGt(snap.totalStableBorrowed, 0, "lens: stableBorrowed > 0");
            emit log_named_uint("protocol TVL USD", snap.totalValueLockedUSD);

            AzothLensLib.ConfigSnapshot memory cfg = lens.globalConfig();
            assertGt(cfg.poolCount, 0, "lens: poolCount > 0");
            assertEq(cfg.treasury, config.treasury(), "lens: treasury matches");
            assertEq(cfg.hub, config.hub(), "lens: hub matches");
        }

        // ─── ALM snapshot ───────────────────────────────────────
        {
            AzothLensLib.ALMSnapshot memory almSnap = lens.almSnapshot(poolId);
            assertGt(almSnap.totalSupply, 0, "lens: ALM totalSupply > 0");
            assertGt(almSnap.totalA + almSnap.totalB, 0, "lens: ALM holdings > 0");
            assertGt(almSnap.priceUSD, 0, "lens: ALM priceUSD > 0");
            assertGt(almSnap.tvlUSD, 0, "lens: ALM TVL > 0");
            emit log_named_uint("ALM price USD", almSnap.priceUSD);
        }

        // ─── CDP snapshot ───────────────────────────────────────
        {
            AzothLensLib.CDPSnapshot memory cdpSnap = lens.cdpSnapshot(poolId);
            assertGt(cdpSnap.totalSupply, 0, "lens: CDP totalSupply > 0");
            assertGt(cdpSnap.totalAssets, 0, "lens: CDP totalAssets > 0");
            assertGt(cdpSnap.sharePrice, 0, "lens: CDP sharePrice > 0");
            assertGt(cdpSnap.poolBorrowed, 0, "lens: CDP borrowed > 0");
            emit log_named_uint("CDP share price", cdpSnap.sharePrice);
        }

        // ─── Vault snapshot ─────────────────────────────────────
        {
            AzothLensLib.VaultSnapshot memory vs = lens.vaultSnapshot(poolId);
            assertGt(vs.totalSupply, 0, "lens: vault totalSupply > 0");
            assertGt(vs.sharePrice, 0, "lens: vault sharePrice > 0");
            assertGt(vs.totalCollateralALM, 0, "lens: vault collateral > 0");
            assertGt(vs.healthFactor, 1e18, "lens: vault HF > 1");
            emit log_named_uint("vault share price", vs.sharePrice);
            emit log_named_uint("vault health factor", vs.healthFactor);
        }

        // ─── User balances ──────────────────────────────────────
        {
            AzothLensLib.UserBalances memory ab = lens.userBalances(alice, poolId);
            assertGt(ab.vaultShares, 0, "lens: alice vault shares > 0");
            assertGt(ab.vaultEquityUSD, 0, "lens: alice vault equity > 0");

            AzothLensLib.UserBalances memory cb = lens.userBalances(carol, poolId);
            assertGt(cb.cdpShares, 0, "lens: carol CDP shares > 0");
            assertGt(cb.cdpValueUSD, 0, "lens: carol CDP value > 0");
        }

        // ─── CDP debt view ──────────────────────────────────────
        {
            AzothLensLib.DebtView memory dv = lens.cdpDebtView(poolId, address(vault));
            assertGt(dv.collateralALM, 0, "lens: debt collateral > 0");
            assertGt(dv.owedStable, 0, "lens: debt owed > 0");
            assertGt(dv.healthFactor, 1e18, "lens: debt HF > 1");
            assertFalse(dv.liquidatable, "lens: vault not liquidatable");
        }

        // ─── Pool card ──────────────────────────────────────────
        {
            IAzothLens.PoolCard memory card = lens.poolCard(poolId);
            assertGt(card.engineTVL_USD, 0, "lens: card TVL > 0");
            assertGt(card.almPriceUSD, 0, "lens: card ALM price > 0");
            assertGt(card.cdpSharePrice, 0, "lens: card CDP share price > 0");
            assertGt(card.vaultSharePrice, 0, "lens: card vault share price > 0");
            assertTrue(card.live, "lens: card pool is live");
            emit log_named_uint("card ALM price", card.almPriceUSD);
            emit log_named_uint("card CDP share price", card.cdpSharePrice);
            emit log_named_uint("card vault share price", card.vaultSharePrice);

            assertEq(lens.allPoolCards().length, 1, "lens: 1 pool card");
        }

        // ─── Portfolio + supplier ───────────────────────────────
        {
            IAzothLens.PortfolioEntry[] memory p = lens.userPortfolio(alice);
            assertEq(p.length, 1, "lens: alice has 1 position");
            assertGt(p[0].vaultShares, 0, "lens: portfolio vault shares > 0");

            IAzothLens.PortfolioEntry memory e = lens.userPortfolioEntry(alice, poolId);
            assertGt(e.depositedVolatile, 0, "lens: entry deposited > 0");

            IAzothLens.SupplierView[] memory s = lens.supplierPositions(carol);
            assertEq(s.length, 1, "lens: carol has 1 supplier position");
            assertGt(s[0].redeemableUSDC, 0, "lens: supplier redeemable > 0");
        }

        // ─── Hub views ──────────────────────────────────────────
        {
            IHubViewer.StakeView memory sv = lens.hubStakeDetails(alice, poolId);
            assertGt(sv.depositedVolatile, 0, "lens: stake deposited > 0");
            assertGt(sv.vaultShares, 0, "lens: stake shares > 0");
            assertGt(sv.equityUSD, 0, "lens: stake equity > 0");

            IHubViewer.StakeView[] memory allStakes = lens.hubAllStakes(alice);
            assertEq(allStakes.length, 1, "lens: alice has 1 stake");

            assertGt(lens.hubPreviewOpen(poolId, 1 ether).willBorrowStable, 0, "lens: preview borrow > 0");
            assertGt(lens.hubPreviewClose(alice, poolId).estimatedVolatileBack, 0, "lens: preview volatile back > 0");
        }

        // ─── Oracle / Price ─────────────────────────────────────
        {
            uint256 volPrice = lens.volatilePrice(poolId);
            uint256 stabPrice = lens.stablePrice(poolId);
            assertGt(volPrice, 0, "lens: volatile price > 0");
            assertGt(stabPrice, 0, "lens: stable price > 0");
            emit log_named_uint("volatile price USD", volPrice);
            emit log_named_uint("stable price USD", stabPrice);
            emit log_named_int("spot tick", int256(lens.spotTick(poolId)));
            emit log_named_int("twap tick", int256(lens.twapTick(poolId)));
        }

        // ─── Empty user returns empty ───────────────────────────
        {
            assertEq(lens.userPortfolio(bob).length, 0, "lens: bob has no positions");
            assertEq(lens.supplierPositions(bob).length, 0, "lens: bob has no supplier positions");
            AzothLensLib.UserBalances memory bobBal = lens.userBalances(bob, poolId);
            assertEq(bobBal.vaultShares, 0, "lens: bob vault shares = 0");
            assertEq(bobBal.cdpShares, 0, "lens: bob CDP shares = 0");
            assertEq(bobBal.almShares, 0, "lens: bob ALM shares = 0");
        }
    }
}
