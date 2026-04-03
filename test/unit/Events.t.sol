// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";

contract EventsTest is AzothTestBase {
    function setUp() public override {
        super.setUp();
        _supplyUsdc(carol, 200_000e6);
    }

    // ═════════════════════════════════════════════════════════════════
    //  AzothConfig Events
    // ═════════════════════════════════════════════════════════════════

    function test_event_ParamUpdated_cdpFeeShareBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("cdpFeeShareBps", 1000, 2000);
        vm.prank(deployer);
        config.setCdpFeeShareBps(2000);
    }

    function test_event_ParamUpdated_protocolFeeShareBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("protocolFeeShareBps", 500, 1000);
        vm.prank(deployer);
        config.setProtocolFeeShareBps(1000);
    }

    function test_event_ParamUpdated_liquidationThresholdBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("liquidationThresholdBps", 12000, 13000);
        vm.prank(deployer);
        config.setLiquidationThresholdBps(13000);
    }

    function test_event_ParamUpdated_liquidationBonusBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("liquidationBonusBps", 500, 600);
        vm.prank(deployer);
        config.setLiquidationBonusBps(600);
    }

    function test_event_ParamUpdated_maxLiquidationCloseBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("maxLiquidationCloseBps", 5000, 6000);
        vm.prank(deployer);
        config.setMaxLiquidationCloseBps(6000);
    }

    function test_event_ParamUpdated_rebalanceCooldownSeconds() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("rebalanceCooldownSeconds", 3600, 7200);
        vm.prank(deployer);
        config.setRebalanceCooldownSeconds(7200);
    }

    function test_event_ParamUpdated_twapWindowSeconds() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("twapWindowSeconds", 1800, 900);
        vm.prank(deployer);
        config.setTwapWindowSeconds(900);
    }

    function test_event_ParamUpdated_maxSwapSlippageBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("maxSwapSlippageBps", 100, 200);
        vm.prank(deployer);
        config.setMaxSwapSlippageBps(200);
    }

    function test_event_ParamUpdated_maxUtilizationBps() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("maxUtilizationBps", 9000, 9500);
        vm.prank(deployer);
        config.setMaxUtilizationBps(9500);
    }

    function test_event_ParamUpdated_treasury() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("treasury", uint256(uint160(deployer)), uint256(uint160(alice)));
        vm.prank(deployer);
        config.setTreasury(alice);
    }

    function test_event_ParamUpdated_hub() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.ParamUpdated("hub", uint256(uint160(address(hub))), uint256(uint160(alice)));
        vm.prank(deployer);
        config.setHub(alice);
    }

    function test_event_PoolStatusChanged() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.PoolStatusChanged(poolId, false);
        vm.prank(deployer);
        config.setPoolLive(poolId, false);
    }

    function test_event_KeeperSet() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.KeeperSet(alice, true);
        vm.prank(deployer);
        config.setKeeper(alice, true);
    }

    function test_event_SwapRouterSet() public {
        vm.expectEmit(true, true, false, true, address(config));
        emit IAzothConfig.SwapRouterSet(alice, true);
        vm.prank(deployer);
        config.setSwapRouter(alice, true);
    }

    // ═════════════════════════════════════════════════════════════════
    //  AzothALM Events
    // ═════════════════════════════════════════════════════════════════

    function test_event_LiquidityAdded() public {
        // Open a position which calls alm.addLiquidity internally
        // Do approve first, then expectEmit, then the hub call
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, true, false, false, address(alm));
        emit IAzothALM.LiquidityAdded(address(vault), address(vault), 0, 0, 0);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_event_LiquidityRemoved() public {
        _openPosition(alice, 1 ether);

        // Close removes liquidity
        vm.startPrank(alice);
        vm.expectEmit(true, true, false, false, address(alm));
        emit IAzothALM.LiquidityRemoved(address(vault), address(vault), 0, 0, 0);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function test_event_RebalanceExecuted() public {
        _openPosition(alice, 1 ether);

        // Move time and price for rebalance
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);

        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.RebalanceExecuted(0, 0, 0, 0, false);

        _rebalance();
    }

    function test_event_RangesUpdated() public {
        _openPosition(alice, 1 ether);

        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);

        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.RangesUpdated(0, 0, 0, 0, 0, 0, 0);

        _rebalance();
    }

    function test_event_EmergencyExit() public {
        _openPosition(alice, 1 ether);

        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.EmergencyExit(0, 0);

        vm.prank(deployer);
        alm.emergencyExitPool();
    }

    function test_event_CdpFeesDrained() public {
        _openPosition(alice, 1 ether);
        _generateFees(100_000e6);

        // Rebalance to accrue fees
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        // Harvest triggers drainCdpFees
        vm.expectEmit(false, false, false, false, address(alm));
        emit IAzothALM.CdpFeesDrained(0, 0);

        _harvestFees();
    }

    function test_event_TreasuryFeesDrained() public {
        _openPosition(alice, 1 ether);
        _generateFees(100_000e6);

        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        vm.expectEmit(true, false, false, false, address(alm));
        emit IAzothALM.TreasuryFeesDrained(deployer, 0, 0);

        vm.prank(deployer);
        alm.drainTreasuryFees(deployer);
    }

    // ═════════════════════════════════════════════════════════════════
    //  AzothCDP Events
    // ═════════════════════════════════════════════════════════════════

    function test_event_DebtOpened() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.DebtOpened(address(vault), 0);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_event_CollateralLocked() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.CollateralLocked(address(vault), 0, 0);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_event_DebtSettled() public {
        _openPosition(alice, 1 ether);

        (, uint256 debt) = cdp.debts(address(vault));

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), debt / 2);

        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.DebtSettled(address(vault), 0, 0);
        hub.payDown(poolId, debt / 2);
        vm.stopPrank();
    }

    function test_event_CollateralUnlocked() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        vm.expectEmit(true, false, false, false, address(cdp));
        emit IAzothCDP.CollateralUnlocked(address(vault), 0, 0);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function test_event_CollateralBoosted_cdp() public {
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

    function test_event_FeesHarvested() public {
        _openPosition(alice, 1 ether);
        _generateFees(100_000e6);

        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        vm.expectEmit(false, false, false, false, address(cdp));
        emit IAzothCDP.FeesHarvested(0, 0, 0);

        _harvestFees();
    }

    function test_event_PositionSeized() public {
        _openPosition(alice, 1 ether);

        // Crash price and oracle to make alice liquidatable
        _crashPriceAndOracle(500 ether, 50_000_000); // $500 ETH

        (, uint256 debt) = cdp.debts(address(vault));

        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), debt / 2);

        vm.expectEmit(true, true, false, false, address(cdp));
        emit IAzothCDP.PositionSeized(address(vault), address(vault), 0, 0, 0, 0);
        hub.liquidate(poolId, alice, debt / 2);
        vm.stopPrank();
    }

    // ═════════════════════════════════════════════════════════════════
    //  AzothHub Events
    // ═════════════════════════════════════════════════════════════════

    function test_event_PositionOpened() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.PositionOpened(alice, poolId, 0, 0, 0);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_event_PositionClosed() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.PositionClosed(alice, poolId, 0, 0, 0);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function test_event_CollateralBoosted_hub() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        IERC20(USDC).approve(address(hub), 1000e6);

        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.CollateralBoosted(alice, poolId, 0, 0, 0);
        hub.topUp(poolId, 0.5 ether, 1000e6);
        vm.stopPrank();
    }

    function test_event_DebtReduced() public {
        _openPosition(alice, 1 ether);

        (, uint256 debt) = cdp.debts(address(vault));

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), debt / 2);

        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.DebtReduced(alice, poolId, 0, 0);
        hub.payDown(poolId, debt / 2);
        vm.stopPrank();
    }

    function test_event_LiquidationTriggered() public {
        _openPosition(alice, 1 ether);

        _crashPriceAndOracle(500 ether, 50_000_000);

        (, uint256 debt) = cdp.debts(address(vault));

        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), debt / 2);

        vm.expectEmit(true, true, true, false, address(hub));
        emit IAzothHub.LiquidationTriggered(alice, poolId, eve, 0, 0);
        hub.liquidate(poolId, alice, debt / 2);
        vm.stopPrank();
    }

    function test_event_PositionReduced() public {
        _openPosition(alice, 2 ether);

        // Pay down half the debt so the debt ratio check passes after reduce
        (, uint256 debt) = cdp.debts(address(vault));
        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), debt / 2);
        hub.payDown(poolId, debt / 2);
        vm.stopPrank();

        (, uint256 almHeld,) = hub.stakes(alice, poolId);
        uint256 removeAmount = almHeld / 4; // Remove 25%

        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.PositionReduced(alice, poolId, 0, 0, 0, 0, 0);

        vm.startPrank(alice);
        hub.reduce(poolId, removeAmount, 0);
        vm.stopPrank();
    }
}
