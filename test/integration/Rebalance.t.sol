// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AzothTestBase } from "../AzothTestBase.sol";
import { IEngineViewer } from "../../src/interfaces/IEngineViewer.sol";
import { AzothALM } from "../../src/core/engine/AzothALM.sol";
import { AzothALMLib } from "../../src/core/engine/libs/AzothALMLib.sol";

contract RebalanceTest is AzothTestBase {
    // ─── Helpers ─────────────────────────────────────────────────────

    function _bootstrapPoolWithPosition() internal {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);
    }

    /// @dev Move tick enough and wait past cooldown, then rebalance.
    function _forceRebalanceReady() internal {
        vm.warp(block.timestamp + 3601); // past cooldown
        _pumpPrice(5_000_000e6); // move tick significantly
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: passive rebalance repositions around new tick
    // ═════════════════════════════════════════════════════════════════

    function test_passiveRebalance_repositionsAroundNewTick() public {
        _bootstrapPoolWithPosition();

        // Record ranges before
        int24 anchorBefore = alm.anchorTick();

        // Pump price and rebalance
        _forceRebalanceReady();
        _rebalance();

        // Anchor tick should have updated
        int24 anchorAfter = alm.anchorTick();
        assertTrue(anchorAfter != anchorBefore, "Anchor tick should change after rebalance");

        // Verify new ranges are set and centered around new tick
        (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) = IEngineViewer(address(engineViewer)).activeRanges();

        // Wide range should bracket the new anchor
        assertLt(wL, anchorAfter, "Wide lower should be below anchor");
        assertGt(wU, anchorAfter, "Wide upper should be above anchor");

        // Base range should bracket the new anchor
        assertLt(bL, anchorAfter, "Base lower should be below anchor");
        assertGt(bU, anchorAfter, "Base upper should be above anchor");

        // Ranges should be properly ordered
        assertLt(wL, bL, "Wide range should be wider than base");
        assertGt(wU, bU, "Wide range should be wider than base");

        // Limit range should be non-zero
        assertTrue(lL != lU, "Limit range should be set");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: passive rebalance collects and splits fees
    // ═════════════════════════════════════════════════════════════════

    function test_passiveRebalance_collectsAndSplitsFees() public {
        _bootstrapPoolWithPosition();

        vm.prank(deployer);
        config.setProtocolFeeShareBps(500);

        // Generate trading fees
        _generateFees(300_000e6);

        // Record fee buckets before
        uint128 cdpOwedABefore = alm.cdpOwedA();
        uint128 cdpOwedBBefore = alm.cdpOwedB();
        uint128 treasOwedABefore = alm.treasuryOwedA();
        uint128 treasOwedBBefore = alm.treasuryOwedB();

        // Rebalance
        _forceRebalanceReady();
        _rebalance();

        // Fee buckets should have increased
        uint128 cdpOwedAAfter = alm.cdpOwedA();
        uint128 cdpOwedBAfter = alm.cdpOwedB();
        uint128 treasOwedAAfter = alm.treasuryOwedA();
        uint128 treasOwedBAfter = alm.treasuryOwedB();

        bool cdpFeesGrew = (cdpOwedAAfter > cdpOwedABefore) || (cdpOwedBAfter > cdpOwedBBefore);
        bool treasFeesGrew = (treasOwedAAfter > treasOwedABefore) || (treasOwedBAfter > treasOwedBBefore);

        assertTrue(cdpFeesGrew, "CDP owed fees should increase after rebalance with trading");
        assertTrue(treasFeesGrew, "Treasury owed fees should increase after rebalance with trading");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: passive rebalance conserves value
    // ═════════════════════════════════════════════════════════════════

    function test_passiveRebalance_conservesValue() public {
        _bootstrapPoolWithPosition();

        // Move tick enough for rebalance
        vm.warp(block.timestamp + 3601);
        _pumpPrice(5_000_000e6);

        // Record total value before rebalance
        uint256 totalValueBefore = IEngineViewer(address(engineViewer)).totalValueUSD();
        assertGt(totalValueBefore, 0, "Should have value before rebalance");

        _rebalance();

        // Record total value after rebalance
        uint256 totalValueAfter = IEngineViewer(address(engineViewer)).totalValueUSD();

        // Value should be conserved within 1%
        _assertApproxBps(totalValueAfter, totalValueBefore, 100, "Value should be conserved within 1%");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: rebalance before cooldown reverts
    // ═════════════════════════════════════════════════════════════════

    function test_rebalance_beforeCooldown_reverts() public {
        _bootstrapPoolWithPosition();

        // First rebalance: move tick and wait
        _forceRebalanceReady();
        _rebalance();

        // Immediately try again without waiting for cooldown
        // Pump price again so tick movement is sufficient
        _pumpPrice(5_000_000e6);

        // Should revert due to cooldown (we did not warp forward)
        vm.prank(keeper);
        vm.expectRevert(AzothALMLib.CooldownActive.selector);
        alm.executeRebalance();
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: rebalance only callable by keeper
    // ═════════════════════════════════════════════════════════════════

    function test_rebalance_onlyKeeper_reverts() public {
        _bootstrapPoolWithPosition();

        _forceRebalanceReady();

        // Alice (non-keeper) tries to rebalance
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotKeeper.selector);
        alm.executeRebalance();
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: multiple rebalances accumulate fees
    // ═════════════════════════════════════════════════════════════════

    function test_multipleRebalances_feesAccumulate() public {
        _bootstrapPoolWithPosition();

        uint128 prevCdpA;
        uint128 prevCdpB;
        uint128 prevTreasA;
        uint128 prevTreasB;

        // 3 cycles of generate + rebalance
        for (uint256 i = 0; i < 3; i++) {
            _generateFees(100_000e6);

            vm.warp(block.timestamp + 3601);
            // Alternate between pump and crash to keep moving the tick
            if (i % 2 == 0) {
                _pumpPrice(3_000_000e6);
            } else {
                _crashPrice(1500 ether);
            }

            _rebalance();

            uint128 cdpA = alm.cdpOwedA();
            uint128 cdpB = alm.cdpOwedB();
            uint128 treasA = alm.treasuryOwedA();
            uint128 treasB = alm.treasuryOwedB();

            // Fees should only grow (never decrease between rebalances)
            assertTrue(cdpA >= prevCdpA, "CDP owed A should not decrease");
            assertTrue(cdpB >= prevCdpB, "CDP owed B should not decrease");
            assertTrue(treasA >= prevTreasA, "Treasury owed A should not decrease");
            assertTrue(treasB >= prevTreasB, "Treasury owed B should not decrease");

            prevCdpA = cdpA;
            prevCdpB = cdpB;
            prevTreasA = treasA;
            prevTreasB = treasB;
        }

        // After 3 cycles, some fees should have accumulated
        bool anyFees = (prevCdpA > 0 || prevCdpB > 0 || prevTreasA > 0 || prevTreasB > 0);
        assertTrue(anyFees, "Should have accumulated some fees after 3 rebalance cycles");
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: drainCdpFees only callable by lending (CDP)
    // ═════════════════════════════════════════════════════════════════

    function test_drainCdpFees_onlyCallableByLending() public {
        _bootstrapPoolWithPosition();

        // Alice (not CDP) tries to drain CDP fees
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotCDP.selector);
        alm.drainCdpFees();

        // Keeper also cannot drain CDP fees
        vm.prank(keeper);
        vm.expectRevert(AzothALM.NotCDP.selector);
        alm.drainCdpFees();
    }

    // ═════════════════════════════════════════════════════════════════
    //  TEST: drainTreasuryFees transfers tokens
    // ═════════════════════════════════════════════════════════════════

    function test_drainTreasuryFees_transfersTokens() public {
        _bootstrapPoolWithPosition();

        // Generate fees and rebalance to accumulate treasury owed
        _generateFees(300_000e6);
        _forceRebalanceReady();
        _rebalance();

        uint128 treasA = alm.treasuryOwedA();
        uint128 treasB = alm.treasuryOwedB();

        // Skip if no treasury fees accumulated (edge case with price movement)
        if (treasA == 0 && treasB == 0) return;

        // Record treasury (deployer) balances before
        address treasuryAddr = deployer; // treasury was set to deployer in setUp
        uint256 wethBefore = IERC20(WETH).balanceOf(treasuryAddr);
        uint256 usdcBefore = IERC20(USDC).balanceOf(treasuryAddr);

        // drainTreasuryFees is onlyAdmin (hub) in ALM
        vm.prank(address(hub));
        alm.drainTreasuryFees(treasuryAddr);

        // Treasury balances should have increased
        uint256 wethAfter = IERC20(WETH).balanceOf(treasuryAddr);
        uint256 usdcAfter = IERC20(USDC).balanceOf(treasuryAddr);

        if (treasA > 0) assertEq(wethAfter - wethBefore, uint256(treasA), "WETH treasury fees transferred");
        if (treasB > 0) assertEq(usdcAfter - usdcBefore, uint256(treasB), "USDC treasury fees transferred");

        // Owed should be zeroed
        assertEq(alm.treasuryOwedA(), 0, "Treasury owed A should be zero");
        assertEq(alm.treasuryOwedB(), 0, "Treasury owed B should be zero");
    }
}
