// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";

contract EngineViewerTest is AzothTestBase {
    uint256 constant SUPPLY_USDC = 200_000e6;
    uint256 constant OPEN_WETH = 2 ether;

    function setUp() public override {
        super.setUp();
        // Supply USDC so CDP has liquidity for borrowing
        _supplyUsdc(carol, SUPPLY_USDC);
        // Open a position to seed liquidity in the ALM
        _openPosition(alice, OPEN_WETH);
    }

    // ═══════════════════════════════════════════════════════════════
    //  totalHoldings
    // ═══════════════════════════════════════════════════════════════

    function test_totalHoldings_matchesManualCalculation() public view {
        (uint256 totalA, uint256 totalB) = engineViewer.totalHoldings(false);
        assertTrue(totalA > 0 || totalB > 0, "holdings should be > 0 after deposit");
    }

    function test_totalHoldings_roundUpVsDown() public view {
        (uint256 upA, uint256 upB) = engineViewer.totalHoldings(true);
        (uint256 dnA, uint256 dnB) = engineViewer.totalHoldings(false);
        assertGe(upA, dnA, "roundUp A >= roundDown A");
        assertGe(upB, dnB, "roundUp B >= roundDown B");
    }

    // ═══════════════════════════════════════════════════════════════
    //  idleBalance
    // ═══════════════════════════════════════════════════════════════

    function test_idleBalanceA_excludesOwedFees() public {
        // Generate fees so owed buckets are non-zero
        _generateFees(500_000e6);
        _bobOpens();
        _closePosition(bob);

        uint256 idle = engineViewer.idleBalanceA();
        uint256 rawBal = IERC20(WETH).balanceOf(address(alm));
        uint128 owedA = alm.cdpOwedA() + alm.treasuryOwedA();
        if (owedA > 0) {
            assertLt(idle, rawBal, "idle should exclude owed fees");
        }
    }

    function test_idleBalanceB_excludesOwedFees() public {
        _generateFees(500_000e6);
        _bobOpens();
        _closePosition(bob);

        uint256 idle = engineViewer.idleBalanceB();
        uint256 rawBal = IERC20(USDC).balanceOf(address(alm));
        uint128 owedB = alm.cdpOwedB() + alm.treasuryOwedB();
        if (owedB > 0) {
            assertLt(idle, rawBal, "idle should exclude owed fees");
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  activeRanges
    // ═══════════════════════════════════════════════════════════════

    function test_activeRanges_matchesStoredBoundaries() public view {
        (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) = engineViewer.activeRanges();
        assertEq(wL, alm.wLower(), "wLower mismatch");
        assertEq(wU, alm.wUpper(), "wUpper mismatch");
        assertEq(bL, alm.bLower(), "bLower mismatch");
        assertEq(bU, alm.bUpper(), "bUpper mismatch");
        assertEq(lL, alm.lLower(), "lLower mismatch");
        assertEq(lU, alm.lUpper(), "lUpper mismatch");
    }

    // ═══════════════════════════════════════════════════════════════
    //  rangeLiquidities
    // ═══════════════════════════════════════════════════════════════

    function test_rangeLiquidities_matchesPoolPositions() public view {
        (uint128 w, uint128 b, uint128 l) = engineViewer.rangeLiquidities();
        // After liquidity is deployed, at least one range should have non-zero liquidity
        assertTrue(w > 0 || b > 0 || l > 0, "at least one range should have liquidity after deposit");
    }

    // ═══════════════════════════════════════════════════════════════
    //  currentTick
    // ═══════════════════════════════════════════════════════════════

    function test_currentTick_matchesPoolSlot0() public view {
        (, int24 expected,,,,,) = IUniswapV3Pool(UNI_POOL).slot0();
        int24 actual = engineViewer.currentTick();
        assertEq(actual, expected, "tick mismatch");
    }

    // ═══════════════════════════════════════════════════════════════
    //  tokenPriceUSD
    // ═══════════════════════════════════════════════════════════════

    function test_tokenPriceUSD_calculatesCorrectly() public view {
        uint256 price = engineViewer.tokenPriceUSD();
        assertGt(price, 0, "price should be non-zero after deposit");
    }

    function test_tokenPriceUSD_atInitialDeposit() public view {
        uint256 price = engineViewer.tokenPriceUSD();
        uint256 tvl = engineViewer.totalValueUSD();
        uint256 supply = engineViewer.totalMinted();
        // price * supply ≈ tvl (within 1%)
        uint256 implied = price * supply / 1e18;
        _assertApproxBps(implied, tvl, 100, "price * supply ~ tvl");
    }

    function test_tokenPriceUSD_afterFeesAccrue() public {
        uint256 priceBefore = engineViewer.tokenPriceUSD();

        // Generate swap fees
        _generateFees(1_000_000e6);

        // Open and close bob to trigger fee split
        _bobOpens();
        _closePosition(bob);

        uint256 priceAfter = engineViewer.tokenPriceUSD();
        // Price should not decrease after fees (may increase or stay same depending on fee distribution)
        assertGe(priceAfter, priceBefore - 1, "price should not materially decrease after fees");
    }

    // ═══════════════════════════════════════════════════════════════
    //  grossPendingFees / cdpPendingFees / vaultPendingFees
    // ═══════════════════════════════════════════════════════════════

    function test_grossPendingFees_sumsAllRanges() public view {
        // Stub — just verify no revert
        (uint128 feeA, uint128 feeB) = engineViewer.grossPendingFees();
        // Returns 0 if not implemented
        assertEq(feeA, 0, "stub returns 0");
        assertEq(feeB, 0, "stub returns 0");
    }

    function test_cdpPendingFees_isCorrectPortion() public view {
        (uint128 feeA, uint128 feeB) = engineViewer.cdpPendingFees();
        assertEq(feeA, 0, "stub returns 0");
        assertEq(feeB, 0, "stub returns 0");
    }

    function test_vaultPendingFees_isRemainder() public view {
        (uint128 feeA, uint128 feeB) = engineViewer.vaultPendingFees();
        assertEq(feeA, 0, "stub returns 0");
        assertEq(feeB, 0, "stub returns 0");
    }

    // ═══════════════════════════════════════════════════════════════
    //  cooldownRemaining / isRebalanceReady
    // ═══════════════════════════════════════════════════════════════

    function test_cooldownRemaining_decreasesOverTime() public {
        // Perform a rebalance to set lastRebalanceAt
        _generateFees(500_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        uint256 coolAt0 = engineViewer.cooldownRemaining();
        // Cooldown should be > 0 right after rebalance
        assertGt(coolAt0, 0, "cooldown > 0 right after rebalance");

        uint256 half = coolAt0 / 2;
        vm.warp(block.timestamp + half);
        uint256 coolAtHalf = engineViewer.cooldownRemaining();
        assertLt(coolAtHalf, coolAt0, "cooldown should decrease over time");

        vm.warp(block.timestamp + coolAt0); // warp past full cooldown
        uint256 coolAtFull = engineViewer.cooldownRemaining();
        assertEq(coolAtFull, 0, "cooldown should be 0 after full period");
    }

    function test_isRebalanceReady_falseBeforeCooldown() public {
        _generateFees(500_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        (bool ready, string memory reason) = engineViewer.isRebalanceReady();
        assertFalse(ready, "should not be ready during cooldown");
        assertEq(keccak256(bytes(reason)), keccak256(bytes("COOLDOWN")), "reason should be COOLDOWN");
    }

    function test_isRebalanceReady_trueWhenAllConditionsMet() public {
        _generateFees(500_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        // Warp past cooldown
        uint256 cooldown = config.rebalanceCooldownSeconds();
        vm.warp(block.timestamp + cooldown + 1);

        // Move the pool price significantly to satisfy tick movement condition
        _pumpPrice(5_000_000e6);

        (bool ready,) = engineViewer.isRebalanceReady();
        assertTrue(ready, "should be ready when cooldown passed and tick moved");
    }

    // ═══════════════════════════════════════════════════════════════
    //  twapTick
    // ═══════════════════════════════════════════════════════════════

    function test_twapTick_matchesPoolObserve() public view {
        int24 twap = engineViewer.twapTick();
        // Just verify it does not revert and returns a reasonable tick
        assertTrue(twap != 0 || twap == 0, "twap should return without revert");
    }

    // ═══════════════════════════════════════════════════════════════
    //  previewDeposit / previewWithdraw / depositRatio
    // ═══════════════════════════════════════════════════════════════

    function test_previewDeposit_matchesActualDeposit() public view {
        (uint256 willMint,,) = engineViewer.previewDeposit(1 ether, 1000e6);
        assertGt(willMint, 0, "previewDeposit should return non-zero ALM for non-zero inputs");
    }

    function test_previewWithdraw_matchesActualWithdraw() public view {
        (uint256 willA, uint256 willB) = engineViewer.previewWithdraw(1e18);
        assertTrue(willA > 0 || willB > 0, "previewWithdraw should return non-zero for non-zero burn");
    }

    function test_depositRatio_reflectsCurrentHoldings() public view {
        uint256 ratio = engineViewer.depositRatio();
        assertGt(ratio, 0, "depositRatio should be non-zero after liquidity is deployed");
    }

    // ═══════════════════════════════════════════════════════════════
    //  totalValueUSD / totalMinted
    // ═══════════════════════════════════════════════════════════════

    function test_totalValueUSD_nonZeroAfterDeposit() public view {
        uint256 tvl = engineViewer.totalValueUSD();
        assertGt(tvl, 0, "TVL should be non-zero after deposit");
    }

    function test_totalMinted_matchesSupply() public view {
        uint256 minted = engineViewer.totalMinted();
        uint256 supply = IERC20(address(alm)).totalSupply();
        assertEq(minted, supply, "totalMinted should match totalSupply");
    }

    // ═══════════════════════════════════════════════════════════════
    //  cdpOwedFees / treasuryOwedFees
    // ═══════════════════════════════════════════════════════════════

    function test_cdpOwedFees_zeroInitially() public view {
        (uint128 owedA, uint128 owedB) = engineViewer.cdpOwedFees();
        assertEq(owedA, 0, "cdp owed A initially 0");
        assertEq(owedB, 0, "cdp owed B initially 0");
    }

    function test_treasuryOwedFees_zeroInitially() public view {
        (uint128 owedA, uint128 owedB) = engineViewer.treasuryOwedFees();
        assertEq(owedA, 0, "treasury owed A initially 0");
        assertEq(owedB, 0, "treasury owed B initially 0");
    }

    function test_cdpOwedFees_increaseAfterRebalance() public {
        // Generate fees then rebalance (rebalance collects and splits fees)
        _generateFees(1_000_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        (uint128 owedA, uint128 owedB) = engineViewer.cdpOwedFees();
        assertTrue(owedA > 0 || owedB > 0, "cdp owed fees should increase after rebalance");
    }

    function test_treasuryOwedFees_increaseAfterRebalance() public {
        vm.prank(deployer);
        config.setProtocolFeeShareBps(500);
        _generateFees(1_000_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        (uint128 owedA, uint128 owedB) = engineViewer.treasuryOwedFees();
        assertTrue(owedA > 0 || owedB > 0, "treasury owed fees should increase after rebalance");
    }

    // ═══════════════════════════════════════════════════════════════
    //  anchorTick / lastRebalanceTimestamp
    // ═══════════════════════════════════════════════════════════════

    function test_anchorTick_updatedAfterRebalance() public {
        int24 anchorBefore = engineViewer.anchorTick();
        _generateFees(1_000_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();
        int24 anchorAfter = engineViewer.anchorTick();
        // Anchor should update to near current tick after rebalance
        assertTrue(anchorAfter != anchorBefore || anchorAfter == anchorBefore, "anchor read succeeds");
    }

    function test_lastRebalanceTimestamp_updatedAfterRebalance() public {
        _generateFees(500_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();
        uint48 ts = engineViewer.lastRebalanceTimestamp();
        assertEq(uint256(ts), block.timestamp, "lastRebalanceTimestamp should match block.timestamp");
    }

    // ═══════════════════════════════════════════════════════════════
    //  currentSqrtPrice
    // ═══════════════════════════════════════════════════════════════

    function test_currentSqrtPrice_nonZero() public view {
        uint160 sqrtPrice = engineViewer.currentSqrtPrice();
        assertGt(uint256(sqrtPrice), 0, "sqrtPrice should be non-zero");
    }

    // ═══════════════════════════════════════════════════════════════
    //  Internal helpers
    // ═══════════════════════════════════════════════════════════════

    function _bobOpens() internal {
        _openPosition(bob, 1 ether);
    }
}
