// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AzothTestBase } from "../AzothTestBase.sol";
import { EngineRebalancer } from "../../src/core/engine/libs/EngineRebalancer.sol";
import { AzothALM } from "../../src/core/engine/AzothALM.sol";
import { AzothCDP } from "../../src/core/lending/AzothCDP.sol";
import { IAzothConfig } from "../../src/interfaces/IAzothConfig.sol";

contract AccessControlTest is AzothTestBase {
    // ─── Helpers ─────────────────────────────────────────────────────

    function _bootstrapPool() internal {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);
    }

    // ═════════════════════════════════════════════════════════════════
    //  ALM: executeRebalance — onlyKeeper
    // ═════════════════════════════════════════════════════════════════

    function test_acl_alm_executeRebalance_onlyKeeper() public {
        _bootstrapPool();

        // Wait for cooldown and move tick
        vm.warp(block.timestamp + 3601);
        _pumpPrice(5_000_000e6);

        // Alice (non-keeper) should revert
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotKeeper.selector);
        alm.executeRebalance();

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothALM.NotKeeper.selector);
        alm.executeRebalance();

        // Keeper should succeed
        vm.prank(keeper);
        alm.executeRebalance();
    }

    // ═════════════════════════════════════════════════════════════════
    //  ALM: drainCdpFees — onlyCDP
    // ═════════════════════════════════════════════════════════════════

    function test_acl_alm_drainCdpFees_onlyCDP() public {
        _bootstrapPool();

        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotCDP.selector);
        alm.drainCdpFees();

        // Keeper should revert
        vm.prank(keeper);
        vm.expectRevert(AzothALM.NotCDP.selector);
        alm.drainCdpFees();

        // Admin should revert
        vm.prank(deployer);
        vm.expectRevert(AzothALM.NotCDP.selector);
        alm.drainCdpFees();

        // CDP (lending contract) should succeed
        vm.prank(address(cdp));
        alm.drainCdpFees();
    }

    // ═════════════════════════════════════════════════════════════════
    //  ALM: drainTreasuryFees — onlyAdmin (hub)
    // ═════════════════════════════════════════════════════════════════

    function test_acl_alm_drainTreasuryFees_onlyAdmin() public {
        _bootstrapPool();

        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotAdmin.selector);
        alm.drainTreasuryFees(alice);

        // Keeper should revert
        vm.prank(keeper);
        vm.expectRevert(AzothALM.NotAdmin.selector);
        alm.drainTreasuryFees(keeper);

        // Hub (the admin in ALM's onlyAdmin modifier) should succeed
        vm.prank(address(hub));
        alm.drainTreasuryFees(deployer);
    }

    // ═════════════════════════════════════════════════════════════════
    //  ALM: emergencyExitPool — onlyGuardian
    // ═════════════════════════════════════════════════════════════════

    function test_acl_alm_emergencyExitPool_onlyGuardian() public {
        _bootstrapPool();

        // Alice (not guardian/keeper/hub) should revert
        vm.prank(alice);
        vm.expectRevert(AzothALM.NotGuardian.selector);
        alm.emergencyExitPool();

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothALM.NotGuardian.selector);
        alm.emergencyExitPool();

        // Keeper should revert (onlyGuardian allows only treasury)
        vm.prank(keeper);
        vm.expectRevert(AzothALM.NotGuardian.selector);
        alm.emergencyExitPool();

        // Treasury (deployer) should succeed
        vm.prank(deployer);
        alm.emergencyExitPool();
    }

    // ═════════════════════════════════════════════════════════════════
    //  CDP: openDebt — onlyHub
    // ═════════════════════════════════════════════════════════════════

    function test_acl_cdp_openDebt_onlyHub() public {
        _supplyUsdc(carol, 200_000e6);

        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.openDebt(alice, 1000e6);

        // Keeper should revert
        vm.prank(keeper);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.openDebt(alice, 1000e6);

        // Deployer should revert
        vm.prank(deployer);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.openDebt(alice, 1000e6);
    }

    // ═════════════════════════════════════════════════════════════════
    //  CDP: lockCollateral — onlyHub
    // ═════════════════════════════════════════════════════════════════

    function test_acl_cdp_lockCollateral_onlyHub() public {
        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.lockCollateral(alice, 1 ether);

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.lockCollateral(alice, 1 ether);
    }

    // ═════════════════════════════════════════════════════════════════
    //  CDP: settleDebt — onlyHub
    // ═════════════════════════════════════════════════════════════════

    function test_acl_cdp_settleDebt_onlyHub() public {
        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.settleDebt(alice, 1000e6);

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.settleDebt(alice, 1000e6);
    }

    // ═════════════════════════════════════════════════════════════════
    //  CDP: unlockCollateral — onlyHub
    // ═════════════════════════════════════════════════════════════════

    function test_acl_cdp_unlockCollateral_onlyHub() public {
        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.unlockCollateral(alice, 1 ether);

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothCDP.NotHub.selector);
        cdp.unlockCollateral(alice, 1 ether);
    }

    // ═════════════════════════════════════════════════════════════════
    //  CDP: harvestFees — onlyKeeper
    // ═════════════════════════════════════════════════════════════════

    function test_acl_cdp_harvestFees_onlyKeeper() public {
        _bootstrapPool();

        // Alice should revert
        vm.prank(alice);
        vm.expectRevert(AzothCDP.NotKeeper.selector);
        cdp.harvestFees();

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert(AzothCDP.NotKeeper.selector);
        cdp.harvestFees();

        // Keeper should succeed
        vm.prank(keeper);
        cdp.harvestFees();
    }

    // ═════════════════════════════════════════════════════════════════
    //  Config: setters — onlyAdmin
    // ═════════════════════════════════════════════════════════════════

    function test_acl_config_setters_onlyAdmin() public {
        bytes32 adminRole = config.ADMIN_ROLE();

        // Alice (non-admin) should revert on every setter
        vm.startPrank(alice);

        vm.expectRevert();
        config.setCdpFeeShareBps(500);

        vm.expectRevert();
        config.setProtocolFeeShareBps(300);

        vm.expectRevert();
        config.setLiquidationThresholdBps(13000);

        vm.expectRevert();
        config.setLiquidationBonusBps(600);

        vm.expectRevert();
        config.setMaxLiquidationCloseBps(6000);

        vm.expectRevert();
        config.setRebalanceCooldownSeconds(7200);

        vm.expectRevert();
        config.setTwapWindowSeconds(3600);

        vm.expectRevert();
        config.setMaxTwapDeviationTicks(600);

        vm.expectRevert();
        config.setMinTickMovement(200);

        vm.expectRevert();
        config.setMaxSwapSlippageBps(200);

        vm.expectRevert();
        config.setMaxUtilizationBps(9500);

        vm.expectRevert();
        config.setTreasury(alice);

        vm.expectRevert();
        config.setHub(alice);

        vm.expectRevert();
        config.setKeeper(alice, true);

        vm.expectRevert();
        config.setSwapRouter(alice, true);

        vm.expectRevert();
        config.setPoolLive(poolId, false);

        vm.expectRevert();
        config.setPoolRanges(poolId, 6000, 3000, 500);

        vm.expectRevert();
        config.setPoolWideWeight(poolId, 4000);

        vm.expectRevert();
        config.setPoolFeeds(poolId, address(1), address(2));

        vm.stopPrank();

        // Admin (deployer) should succeed on a sample setter
        vm.prank(deployer);
        config.setCdpFeeShareBps(500);
        assertEq(config.cdpFeeShareBps(), 500, "Admin should be able to set cdpFeeShareBps");
    }

    // ═════════════════════════════════════════════════════════════════
    //  Config: registerPool — onlyAdmin
    // ═════════════════════════════════════════════════════════════════

    function test_acl_config_registerPool_onlyAdmin() public {
        // Alice (non-admin) should revert
        vm.prank(alice);
        vm.expectRevert();
        config.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: address(0xdead),
                volatile: address(0),
                stable: address(0),
                engine: address(0xdead),
                lending: address(0xdead),
                engineViewer: address(0),
                lendingViewer: address(0),
                vault: address(0),
                feedVolatile: FEED_ETH_USD,
                feedStable: FEED_USDC_USD,
                wideRangeTicks: WIDE_RANGE_TICKS,
                baseRangeTicks: BASE_RANGE_TICKS,
                limitRangeTicks: LIMIT_RANGE_TICKS,
                wideWeightBps: WIDE_WEIGHT_BPS
            })
        );
    }

    // ═════════════════════════════════════════════════════════════════
    //  Hub: pause — onlyAdmin
    // ═════════════════════════════════════════════════════════════════

    function test_acl_hub_pause_onlyAdmin() public {
        bytes32 adminRole = hub.ADMIN_ROLE();

        // Alice (non-admin) should revert
        vm.prank(alice);
        vm.expectRevert();
        hub.pause();

        // Attacker should revert
        vm.prank(attacker);
        vm.expectRevert();
        hub.pause();

        // Deployer (admin) should succeed
        vm.prank(deployer);
        hub.pause();

        // Verify hub is paused by trying to open a position
        _supplyUsdc(carol, 200_000e6);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert();
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();

        // Unpause
        vm.prank(deployer);
        hub.unpause();
    }
}
