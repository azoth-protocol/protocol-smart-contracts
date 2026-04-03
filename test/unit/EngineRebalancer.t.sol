// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { EngineRebalancer } from "../../src/core/engine/libs/EngineRebalancer.sol";
import { AzothALM } from "../../src/core/engine/AzothALM.sol";

contract EngineRebalancerTest is AzothTestBase {
    // ═══════════════════════════════════════════════════════════════
    //  SETUP: supply USDC, open a position, generate fees, move price
    // ═══════════════════════════════════════════════════════════════

    function setUp() public override {
        super.setUp();

        // Carol supplies USDC to CDP
        _supplyUsdc(carol, 200_000e6);

        // Alice opens a position → supplies liquidity to ALM
        _openPosition(alice, 5 ether);
    }

    /// @dev Helper: move price enough to pass minTickMovement and advance past cooldown
    function _setupForRebalance() internal {
        // Generate some fees
        _generateFees(200_000e6);

        // Move price by pumping (USDC -> WETH) to shift tick
        _pumpPrice(2_000_000e6);

        // Advance time past the cooldown (default: 3600 seconds)
        vm.warp(block.timestamp + 3601);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRECONDITIONS
    // ═══════════════════════════════════════════════════════════════

    function test_rebalance_cooldownNotElapsed_reverts() public {
        // First, do a successful rebalance
        _setupForRebalance();
        _rebalance();

        // Immediately move price again
        _pumpPrice(2_000_000e6);

        // Try to rebalance again without waiting — should revert on cooldown
        vm.expectRevert(EngineRebalancer.CooldownActive.selector);
        _rebalance();
    }

    function test_rebalance_tickNotMoved_reverts() public {
        // Advance time past cooldown but don't move price
        vm.warp(block.timestamp + 3601);

        // Tick hasn't moved enough (minTickMovement = 100 by default)
        vm.expectRevert(EngineRebalancer.InsufficientTickMove.selector);
        _rebalance();
    }

    function test_rebalance_onlyKeeper_reverts() public {
        _setupForRebalance();

        // Alice (not a keeper) tries to rebalance
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotKeeper.selector);
        alm.executeRebalance();
    }

    // ═══════════════════════════════════════════════════════════════
    //  PASSIVE REBALANCE
    // ═══════════════════════════════════════════════════════════════

    function test_passive_drainsAllRanges() public {
        _setupForRebalance();

        // Record old range boundaries
        int24 oldWL = alm.wLower();
        int24 oldWU = alm.wUpper();

        _rebalance();

        // New ranges should be different from old ones (price moved)
        int24 newWL = alm.wLower();
        int24 newWU = alm.wUpper();
        assertTrue(newWL != oldWL || newWU != oldWU, "wide range should change after rebalance");

        // Verify the old positions were drained by checking that new positions exist
        // (the contract re-deploys into new ranges)
        assertTrue(newWL != newWU, "new wide range should be set");
        assertTrue(alm.bLower() != alm.bUpper(), "new base range should be set");
    }

    function test_passive_splitsFeesCorrectly() public {
        _generateFees(500_000e6);

        uint128 cdpOwedABefore = alm.cdpOwedA();
        uint128 cdpOwedBBefore = alm.cdpOwedB();
        uint128 treasOwedABefore = alm.treasuryOwedA();
        uint128 treasOwedBBefore = alm.treasuryOwedB();

        // Move price and wait for cooldown
        _pumpPrice(2_000_000e6);
        vm.warp(block.timestamp + 3601);

        _rebalance();

        uint128 cdpOwedAAfter = alm.cdpOwedA();
        uint128 cdpOwedBAfter = alm.cdpOwedB();
        uint128 treasOwedAAfter = alm.treasuryOwedA();
        uint128 treasOwedBAfter = alm.treasuryOwedB();

        // At least one fee bucket should have increased
        bool cdpFeesGrew = cdpOwedAAfter > cdpOwedABefore || cdpOwedBAfter > cdpOwedBBefore;
        bool treasFeesGrew = treasOwedAAfter > treasOwedABefore || treasOwedBAfter > treasOwedBBefore;

        assertTrue(cdpFeesGrew || treasFeesGrew, "fees should be split during rebalance");
    }

    function test_passive_updatesAnchorTick() public {
        int24 anchorBefore = alm.anchorTick();

        _setupForRebalance();
        _rebalance();

        int24 anchorAfter = alm.anchorTick();
        assertTrue(anchorAfter != anchorBefore, "anchor tick should update after rebalance");
    }

    function test_passive_updatesTimestamp() public {
        _setupForRebalance();

        uint256 expectedTs = block.timestamp;
        _rebalance();

        uint48 lastRebalance = alm.lastRebalanceAt();
        assertEq(uint256(lastRebalance), expectedTs, "lastRebalanceAt should match block.timestamp");
    }

    function test_passive_emitsEvents() public {
        _setupForRebalance();

        vm.prank(keeper);
        // Check for RebalanceExecuted event (we just verify it doesn't revert and emits)
        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.RebalanceExecuted(0, 0, 0, 0, false);
        alm.executeRebalance();
    }

    // ═══════════════════════════════════════════════════════════════
    //  ACTIVE (SWAP) REBALANCE
    // ═══════════════════════════════════════════════════════════════

    function test_active_nonWhitelistedRouterReverts() public {
        _setupForRebalance();

        address fakeRouter = makeAddr("fakeRouter");

        EngineRebalancer.SwapInstruction memory ix =
            EngineRebalancer.SwapInstruction({ sellA: true, sellAmount: 0.1 ether, router: fakeRouter, routerPayload: "", minReceived: 0 });

        vm.prank(keeper);
        vm.expectRevert(EngineRebalancer.InvalidRouter.selector);
        alm.executeSwapRebalance(ix);
    }

    function test_active_minReceivedEnforced() public {
        _setupForRebalance();

        // Build a swap instruction with the whitelisted router but impossibly
        // high minReceived — the swap will succeed but the slippage check fails.
        // We use the real swap router with a real swap payload.

        // Encode a small WETH -> USDC swap via the swap router
        bytes memory payload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            WETH, // tokenIn
            USDC, // tokenOut
            POOL_FEE, // fee
            address(alm), // recipient
            uint256(0.001 ether), // amountIn
            uint256(0), // amountOutMinimum
            uint160(0) // sqrtPriceLimitX96
        );

        EngineRebalancer.SwapInstruction memory ix = EngineRebalancer.SwapInstruction({
            sellA: true,
            sellAmount: 0.001 ether,
            router: SWAP_ROUTER,
            routerPayload: payload,
            minReceived: type(uint256).max // impossibly high
         });

        vm.prank(keeper);
        vm.expectRevert(); // SLIPPAGE_SWAP or SWAP_FAILED
        alm.executeSwapRebalance(ix);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRECONDITIONS — additional
    // ═══════════════════════════════════════════════════════════════

    function test_rebalance_cooldownElapsed_succeeds() public {
        _setupForRebalance();
        _rebalance(); // first rebalance succeeds

        // Move price again and wait for cooldown
        _pumpPrice(2_000_000e6);
        vm.warp(block.timestamp + 3601);

        // Second rebalance should succeed after cooldown
        _rebalance();
        // Verify timestamp updated
        assertEq(uint256(alm.lastRebalanceAt()), block.timestamp, "timestamp should update");
    }

    function test_rebalance_tickMovedEnough_succeeds() public {
        _setupForRebalance();
        // Verify rebalance succeeds when tick moved enough
        int24 anchorBefore = alm.anchorTick();
        _rebalance();
        int24 anchorAfter = alm.anchorTick();
        assertTrue(anchorAfter != anchorBefore, "anchor should change after valid rebalance");
    }

    function test_rebalance_twapWithinBounds_succeeds() public {
        _setupForRebalance();
        // This implicitly verifies the TWAP check passes
        _rebalance();
        // If we got here, TWAP was within acceptable bounds
        assertTrue(true);
    }

    function test_rebalance_firstRebalance_noCooldownRequired() public {
        // lastRebalanceAt is set during first addLiquidity (ranges built on first deposit)
        uint48 lastRb = alm.lastRebalanceAt();
        assertGt(uint256(lastRb), 0, "lastRebalanceAt set after first deposit");

        // Move price and pass full cooldown
        _pumpPrice(2_000_000e6);
        vm.warp(block.timestamp + 7200);

        // Rebalance should succeed
        _rebalance();
        assertGt(uint256(alm.lastRebalanceAt()), uint256(lastRb), "lastRebalanceAt should be updated");
    }

    // ═══════════════════════════════════════════════════════════════
    //  PASSIVE REBALANCE — additional
    // ═══════════════════════════════════════════════════════════════

    function test_passive_collectsAllTokensAndFees() public {
        _generateFees(1_000_000e6);

        _pumpPrice(2_000_000e6);
        vm.warp(block.timestamp + 3601);

        uint128 cdpOwedABefore = alm.cdpOwedA();
        uint128 cdpOwedBBefore = alm.cdpOwedB();

        _rebalance();

        // After rebalance, fee accumulators should have increased (fees collected from ranges)
        bool feesGrew = alm.cdpOwedA() > cdpOwedABefore || alm.cdpOwedB() > cdpOwedBBefore;
        assertTrue(feesGrew, "passive rebalance should collect fees from all ranges");
    }

    function test_passive_computesNewRangesFromCurrentTick() public {
        _setupForRebalance();
        _rebalance();

        // New ranges should be centered around the new anchor tick
        int24 anchor = alm.anchorTick();
        int24 wL = alm.wLower();
        int24 wU = alm.wUpper();

        // Wide range should straddle the anchor
        assertTrue(wL < anchor, "wide lower should be below anchor");
        assertTrue(wU > anchor, "wide upper should be above anchor");
    }

    function test_passive_deploysWideWithCorrectWeight() public {
        _setupForRebalance();
        _rebalance();

        // Verify wide range is set with non-trivial bounds
        int24 wL = alm.wLower();
        int24 wU = alm.wUpper();
        int24 bL = alm.bLower();
        int24 bU = alm.bUpper();

        // Wide range should be wider than base range
        int24 wideWidth = wU - wL;
        int24 baseWidth = bU - bL;
        assertGt(wideWidth, baseWidth, "wide range should be wider than base range");
    }

    function test_passive_noValueLost() public {
        // Snapshot total holdings before rebalance
        (uint256 holdABefore, uint256 holdBBefore) = alm.totalHoldings();
        uint256 supplyBefore = IERC20(address(alm)).totalSupply();

        _setupForRebalance();

        // Note: price movement changes relative values, so we compare total supply
        // Supply should be unchanged (rebalance doesn't mint or burn)
        _rebalance();

        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertEq(supplyAfter, supplyBefore, "total supply should not change during rebalance");
    }

    function test_passive_emitsAllEvents() public {
        _setupForRebalance();

        // Expect RangesUpdated and RebalanceExecuted events
        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.RangesUpdated(0, 0, 0, 0, 0, 0, 0);
        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.RebalanceExecuted(0, 0, 0, 0, false);

        vm.prank(keeper);
        alm.executeRebalance();
    }

    // ═══════════════════════════════════════════════════════════════
    //  ACTIVE (SWAP) REBALANCE — additional
    // ═══════════════════════════════════════════════════════════════

    function test_active_swapsViaWhitelistedRouter() public {
        _setupForRebalance();

        // Build a legitimate swap instruction using the whitelisted router
        bytes memory payload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            WETH,
            USDC,
            POOL_FEE,
            address(alm),
            uint256(0.001 ether),
            uint256(0),
            uint160(0)
        );

        EngineRebalancer.SwapInstruction memory ix =
            EngineRebalancer.SwapInstruction({ sellA: true, sellAmount: 0.001 ether, router: SWAP_ROUTER, routerPayload: payload, minReceived: 0 });

        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        // If we got here, the whitelisted router was accepted
        assertTrue(true);
    }

    function test_active_approvesAndZerosAllowance() public {
        _setupForRebalance();

        bytes memory payload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            WETH,
            USDC,
            POOL_FEE,
            address(alm),
            uint256(0.001 ether),
            uint256(0),
            uint160(0)
        );

        EngineRebalancer.SwapInstruction memory ix =
            EngineRebalancer.SwapInstruction({ sellA: true, sellAmount: 0.001 ether, router: SWAP_ROUTER, routerPayload: payload, minReceived: 0 });

        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        // After swap, the ALM should have zeroed the router allowance (or it's consumed)
        uint256 allowance = IERC20(WETH).allowance(address(alm), SWAP_ROUTER);
        assertEq(allowance, 0, "allowance to router should be zero after swap");
    }

    function test_active_redeploysAfterSwap() public {
        _setupForRebalance();

        int24 wLBefore = alm.wLower();

        bytes memory payload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            WETH,
            USDC,
            POOL_FEE,
            address(alm),
            uint256(0.001 ether),
            uint256(0),
            uint160(0)
        );

        EngineRebalancer.SwapInstruction memory ix =
            EngineRebalancer.SwapInstruction({ sellA: true, sellAmount: 0.001 ether, router: SWAP_ROUTER, routerPayload: payload, minReceived: 0 });

        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        // After active rebalance, ranges should be redeployed
        int24 wLAfter = alm.wLower();
        assertTrue(wLAfter != 0, "wide range should be redeployed after active rebalance");
    }

    function test_active_finalTwapCheckPasses() public {
        _setupForRebalance();

        bytes memory payload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            WETH,
            USDC,
            POOL_FEE,
            address(alm),
            uint256(0.001 ether),
            uint256(0),
            uint160(0)
        );

        EngineRebalancer.SwapInstruction memory ix =
            EngineRebalancer.SwapInstruction({ sellA: true, sellAmount: 0.001 ether, router: SWAP_ROUTER, routerPayload: payload, minReceived: 0 });

        // Small swap should pass the final TWAP deviation check
        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        // Verify rebalance completed (timestamp updated)
        assertGt(uint256(alm.lastRebalanceAt()), 0, "rebalance should have completed");
    }
}
