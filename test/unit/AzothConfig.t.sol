// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AzothTestBase } from "../../test/AzothTestBase.sol";
import { AzothConfig } from "../../src/core/registry/AzothConfig.sol";
import { IAzothConfig } from "../../src/interfaces/IAzothConfig.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";

contract AzothConfigTest is AzothTestBase {
    // ═══════════════════════════════════════════════════════════════
    //  INITIALIZATION
    // ═══════════════════════════════════════════════════════════════

    function test_config_initialize_setsAdmin() public view {
        assertTrue(config.hasRole(config.DEFAULT_ADMIN_ROLE(), deployer));
        assertTrue(config.hasRole(config.ADMIN_ROLE(), deployer));
    }

    function test_config_initialize_cannotReinitialize() public {
        vm.expectRevert();
        config.initialize(alice);
    }

    function test_config_initialize_defaultParams() public view {
        assertEq(config.cdpFeeShareBps(), 1000);
        assertEq(config.protocolFeeShareBps(), 500);
        assertEq(config.liquidationThresholdBps(), 12000);
        assertEq(config.liquidationBonusBps(), 500);
        assertEq(config.maxLiquidationCloseBps(), 5000);
        assertEq(config.rebalanceCooldownSeconds(), 3600);
        assertEq(config.twapWindowSeconds(), 1800);
        assertEq(config.maxTwapDeviationTicks(), 500);
        assertEq(config.minTickMovement(), 100);
        assertEq(config.maxSwapSlippageBps(), 100);
        assertEq(config.maxUtilizationBps(), 9000);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: cdpFeeShareBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setCdpFeeShareBps_updatesValue() public {
        vm.prank(deployer);
        config.setCdpFeeShareBps(2000);
        assertEq(config.cdpFeeShareBps(), 2000);
    }

    function test_config_setCdpFeeShareBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("cdpFeeShareBps", 1000, 2000);
        config.setCdpFeeShareBps(2000);
    }

    function test_config_setCdpFeeShareBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setCdpFeeShareBps(2000);
    }

    function test_config_setCdpFeeShareBps_boundaryMax() public {
        vm.startPrank(deployer);
        config.setProtocolFeeShareBps(0);
        config.setCdpFeeShareBps(10000);
        vm.stopPrank();
        assertEq(config.cdpFeeShareBps(), 10000);
    }

    function test_config_setCdpFeeShareBps_overflow() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setCdpFeeShareBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: liquidationThresholdBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setLiquidationThresholdBps_updatesValue() public {
        vm.prank(deployer);
        config.setLiquidationThresholdBps(15000);
        assertEq(config.liquidationThresholdBps(), 15000);
    }

    function test_config_setLiquidationThresholdBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("liquidationThresholdBps", 12000, 15000);
        config.setLiquidationThresholdBps(15000);
    }

    function test_config_setLiquidationThresholdBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setLiquidationThresholdBps(15000);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: treasury
    // ═══════════════════════════════════════════════════════════════

    function test_config_setTreasury_updatesValue() public {
        vm.prank(deployer);
        config.setTreasury(alice);
        assertEq(config.treasury(), alice);
    }

    function test_config_setTreasury_emitsEvent() public {
        uint256 oldVal = uint256(uint160(deployer));
        uint256 newVal = uint256(uint160(alice));
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("treasury", oldVal, newVal);
        config.setTreasury(alice);
    }

    function test_config_setTreasury_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setTreasury(alice);
    }

    function test_config_setTreasury_zeroAddressReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.ZeroAddr.selector);
        config.setTreasury(address(0));
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL REGISTRATION
    // ═══════════════════════════════════════════════════════════════

    function test_config_registerPool_storesAllFields() public view {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.engine, address(alm));
        assertEq(p.lending, address(cdp));
        assertEq(p.uniPool, UNI_POOL);
        assertEq(p.feedVolatile, FEED_ETH_USD);
        assertEq(p.feedStable, FEED_USDC_USD);
        assertEq(p.wideRangeTicks, WIDE_RANGE_TICKS);
        assertEq(p.baseRangeTicks, BASE_RANGE_TICKS);
        assertEq(p.limitRangeTicks, LIMIT_RANGE_TICKS);
        assertEq(p.wideWeightBps, WIDE_WEIGHT_BPS);
        assertTrue(p.live);
    }

    function test_config_registerPool_fetchesDecimalsAutomatically() public view {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        // UNI_POOL is WETH/USDC, token0=WETH(18), token1=USDC(6)
        assertEq(p.decimalsVolatile, 18);
        assertEq(p.decimalsStable, 6);
    }

    function test_config_registerPool_computesPoolIdCorrectly() public view {
        bytes32 expected = keccak256(abi.encodePacked(UNI_POOL));
        assertEq(poolId, expected);
    }

    function test_config_registerPool_emitsEvent() public {
        // Deploy a fresh config to register a new pool
        AzothConfig freshImpl = new AzothConfig();
        AzothConfig freshConfig = AzothConfig(address(new ERC1967Proxy(address(freshImpl), abi.encodeCall(AzothConfig.initialize, (address(this))))));

        vm.expectEmit(false, false, false, false);
        emit IAzothConfig.PoolRegistered(bytes32(0), UNI_POOL, address(alm), address(cdp), WETH, USDC);

        freshConfig.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: address(alm),
                lending: address(cdp),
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

    function test_config_registerPool_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: address(0xdead),
                volatile: address(0),
                stable: address(0),
                engine: address(alm),
                lending: address(cdp),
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

    function test_config_registerPool_duplicateReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolExists.selector);
        config.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: address(alm),
                lending: address(cdp),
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

    function test_config_registerPool_tickAlignmentReverts() public {
        // tickSpacing for the 500-fee pool is 10; use 5313 (not divisible by 10)
        AzothConfig freshImpl = new AzothConfig();
        AzothConfig freshConfig = AzothConfig(address(new ERC1967Proxy(address(freshImpl), abi.encodeCall(AzothConfig.initialize, (address(this))))));

        vm.expectRevert(AzothConfig.WideTickAlign.selector);
        freshConfig.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: address(alm),
                lending: address(cdp),
                engineViewer: address(0),
                lendingViewer: address(0),
                vault: address(0),
                feedVolatile: FEED_ETH_USD,
                feedStable: FEED_USDC_USD,
                wideRangeTicks: 5313,
                baseRangeTicks: BASE_RANGE_TICKS,
                limitRangeTicks: LIMIT_RANGE_TICKS,
                wideWeightBps: WIDE_WEIGHT_BPS
            })
        );
    }

    function test_config_registerPool_orderingReverts() public {
        // wide <= base should revert
        AzothConfig freshImpl = new AzothConfig();
        AzothConfig freshConfig = AzothConfig(address(new ERC1967Proxy(address(freshImpl), abi.encodeCall(AzothConfig.initialize, (address(this))))));

        vm.expectRevert(AzothConfig.WideGtBase.selector);
        freshConfig.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: address(alm),
                lending: address(cdp),
                engineViewer: address(0),
                lendingViewer: address(0),
                vault: address(0),
                feedVolatile: FEED_ETH_USD,
                feedStable: FEED_USDC_USD,
                wideRangeTicks: BASE_RANGE_TICKS,
                baseRangeTicks: BASE_RANGE_TICKS,
                limitRangeTicks: LIMIT_RANGE_TICKS,
                wideWeightBps: WIDE_WEIGHT_BPS
            })
        );
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL MANAGEMENT
    // ═══════════════════════════════════════════════════════════════

    function test_config_setPoolLive_toggles() public {
        vm.startPrank(deployer);
        config.setPoolLive(poolId, false);
        assertFalse(config.isPoolLive(poolId));

        config.setPoolLive(poolId, true);
        assertTrue(config.isPoolLive(poolId));
        vm.stopPrank();
    }

    function test_config_setPoolLive_nonexistentReverts() public {
        bytes32 fakeId = keccak256("FAKE");
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolNotFound.selector);
        config.setPoolLive(fakeId, false);
    }

    // ═══════════════════════════════════════════════════════════════
    //  READ FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    function test_config_getPool_returnsCorrectStruct() public view {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.uniPool, UNI_POOL);
        assertEq(p.engine, address(alm));
        assertEq(p.lending, address(cdp));
        assertTrue(p.live);
    }

    function test_config_getPoolCount_afterRegistration() public view {
        assertEq(config.getPoolCount(), 1);
    }

    function test_config_getAllPoolIds_returnsArray() public view {
        bytes32[] memory ids = config.getAllPoolIds();
        assertEq(ids.length, 1);
        assertEq(ids[0], poolId);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: protocolFeeShareBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setProtocolFeeShareBps_updatesValue() public {
        vm.prank(deployer);
        config.setProtocolFeeShareBps(2000);
        assertEq(config.protocolFeeShareBps(), 2000);
    }

    function test_config_setProtocolFeeShareBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("protocolFeeShareBps", 500, 2000);
        config.setProtocolFeeShareBps(2000);
    }

    function test_config_setProtocolFeeShareBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setProtocolFeeShareBps(2000);
    }

    function test_config_setProtocolFeeShareBps_boundaryMax() public {
        vm.startPrank(deployer);
        config.setCdpFeeShareBps(0);
        config.setProtocolFeeShareBps(10000);
        vm.stopPrank();
        assertEq(config.protocolFeeShareBps(), 10000);
    }

    function test_config_setProtocolFeeShareBps_boundaryZero() public {
        vm.prank(deployer);
        config.setProtocolFeeShareBps(0);
        assertEq(config.protocolFeeShareBps(), 0);
    }

    function test_config_setProtocolFeeShareBps_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setProtocolFeeShareBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: cdpFeeShareBps (remaining tests)
    // ═══════════════════════════════════════════════════════════════

    function test_config_setCdpFeeShareBps_boundaryZero() public {
        vm.prank(deployer);
        config.setCdpFeeShareBps(0);
        assertEq(config.cdpFeeShareBps(), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: liquidationThresholdBps (remaining tests)
    // ═══════════════════════════════════════════════════════════════

    function test_config_setLiquidationThresholdBps_boundaryMax() public {
        // liquidationThresholdBps is uint24 (max 16777215), no OOB check in contract
        vm.prank(deployer);
        config.setLiquidationThresholdBps(20000);
        assertEq(config.liquidationThresholdBps(), 20000);
    }

    function test_config_setLiquidationThresholdBps_boundaryZero() public {
        vm.prank(deployer);
        config.setLiquidationThresholdBps(0);
        assertEq(config.liquidationThresholdBps(), 0);
    }

    function test_config_setLiquidationThresholdBps_overflowProtection() public {
        // uint24 max is 16777215, values above are truncated at solidity level
        // Test high but valid value
        vm.prank(deployer);
        config.setLiquidationThresholdBps(16777215);
        assertEq(config.liquidationThresholdBps(), 16777215);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: liquidationBonusBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setLiquidationBonusBps_updatesValue() public {
        vm.prank(deployer);
        config.setLiquidationBonusBps(1000);
        assertEq(config.liquidationBonusBps(), 1000);
    }

    function test_config_setLiquidationBonusBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("liquidationBonusBps", 500, 1000);
        config.setLiquidationBonusBps(1000);
    }

    function test_config_setLiquidationBonusBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setLiquidationBonusBps(1000);
    }

    function test_config_setLiquidationBonusBps_boundaryMax() public {
        vm.prank(deployer);
        config.setLiquidationBonusBps(10000);
        assertEq(config.liquidationBonusBps(), 10000);
    }

    function test_config_setLiquidationBonusBps_boundaryZero() public {
        vm.prank(deployer);
        config.setLiquidationBonusBps(0);
        assertEq(config.liquidationBonusBps(), 0);
    }

    function test_config_setLiquidationBonusBps_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setLiquidationBonusBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: maxLiquidationCloseBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setMaxLiquidationCloseBps_updatesValue() public {
        vm.prank(deployer);
        config.setMaxLiquidationCloseBps(7500);
        assertEq(config.maxLiquidationCloseBps(), 7500);
    }

    function test_config_setMaxLiquidationCloseBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("maxLiquidationCloseBps", 5000, 7500);
        config.setMaxLiquidationCloseBps(7500);
    }

    function test_config_setMaxLiquidationCloseBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setMaxLiquidationCloseBps(7500);
    }

    function test_config_setMaxLiquidationCloseBps_boundaryMax() public {
        vm.prank(deployer);
        config.setMaxLiquidationCloseBps(10000);
        assertEq(config.maxLiquidationCloseBps(), 10000);
    }

    function test_config_setMaxLiquidationCloseBps_boundaryZero() public {
        vm.prank(deployer);
        config.setMaxLiquidationCloseBps(0);
        assertEq(config.maxLiquidationCloseBps(), 0);
    }

    function test_config_setMaxLiquidationCloseBps_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setMaxLiquidationCloseBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: rebalanceCooldownSeconds
    // ═══════════════════════════════════════════════════════════════

    function test_config_setRebalanceCooldownSeconds_updatesValue() public {
        vm.prank(deployer);
        config.setRebalanceCooldownSeconds(7200);
        assertEq(config.rebalanceCooldownSeconds(), 7200);
    }

    function test_config_setRebalanceCooldownSeconds_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("rebalanceCooldownSeconds", 3600, 7200);
        config.setRebalanceCooldownSeconds(7200);
    }

    function test_config_setRebalanceCooldownSeconds_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setRebalanceCooldownSeconds(7200);
    }

    function test_config_setRebalanceCooldownSeconds_boundaryMax() public {
        // uint32 max
        vm.prank(deployer);
        config.setRebalanceCooldownSeconds(type(uint32).max);
        assertEq(config.rebalanceCooldownSeconds(), type(uint32).max);
    }

    function test_config_setRebalanceCooldownSeconds_boundaryZero() public {
        vm.prank(deployer);
        config.setRebalanceCooldownSeconds(0);
        assertEq(config.rebalanceCooldownSeconds(), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: twapWindowSeconds
    // ═══════════════════════════════════════════════════════════════

    function test_config_setTwapWindowSeconds_updatesValue() public {
        vm.prank(deployer);
        config.setTwapWindowSeconds(900);
        assertEq(config.twapWindowSeconds(), 900);
    }

    function test_config_setTwapWindowSeconds_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("twapWindowSeconds", 1800, 900);
        config.setTwapWindowSeconds(900);
    }

    function test_config_setTwapWindowSeconds_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setTwapWindowSeconds(900);
    }

    function test_config_setTwapWindowSeconds_boundaryMax() public {
        vm.prank(deployer);
        config.setTwapWindowSeconds(type(uint32).max);
        assertEq(config.twapWindowSeconds(), type(uint32).max);
    }

    function test_config_setTwapWindowSeconds_boundaryZero() public {
        vm.prank(deployer);
        config.setTwapWindowSeconds(0);
        assertEq(config.twapWindowSeconds(), 0);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: maxTwapDeviationTicks
    // ═══════════════════════════════════════════════════════════════

    function test_config_setMaxTwapDeviationTicks_updatesValue() public {
        vm.prank(deployer);
        config.setMaxTwapDeviationTicks(1000);
        assertEq(config.maxTwapDeviationTicks(), 1000);
    }

    function test_config_setMaxTwapDeviationTicks_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("maxTwapDeviationTicks", uint256(uint24(int24(500))), uint256(uint24(int24(1000))));
        config.setMaxTwapDeviationTicks(1000);
    }

    function test_config_setMaxTwapDeviationTicks_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setMaxTwapDeviationTicks(1000);
    }

    function test_config_setMaxTwapDeviationTicks_boundaryMax() public {
        // int24 max is 8388607
        vm.prank(deployer);
        config.setMaxTwapDeviationTicks(type(int24).max);
        assertEq(config.maxTwapDeviationTicks(), type(int24).max);
    }

    function test_config_setMaxTwapDeviationTicks_boundaryZero() public {
        vm.prank(deployer);
        config.setMaxTwapDeviationTicks(0);
        assertEq(config.maxTwapDeviationTicks(), 0);
    }

    function test_config_setMaxTwapDeviationTicks_negativeValue() public {
        vm.prank(deployer);
        config.setMaxTwapDeviationTicks(-100);
        assertEq(config.maxTwapDeviationTicks(), -100);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: minTickMovement
    // ═══════════════════════════════════════════════════════════════

    function test_config_setMinTickMovement_updatesValue() public {
        vm.prank(deployer);
        config.setMinTickMovement(200);
        assertEq(config.minTickMovement(), 200);
    }

    function test_config_setMinTickMovement_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("minTickMovement", uint256(uint24(int24(100))), uint256(uint24(int24(200))));
        config.setMinTickMovement(200);
    }

    function test_config_setMinTickMovement_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setMinTickMovement(200);
    }

    function test_config_setMinTickMovement_boundaryMax() public {
        vm.prank(deployer);
        config.setMinTickMovement(type(int24).max);
        assertEq(config.minTickMovement(), type(int24).max);
    }

    function test_config_setMinTickMovement_boundaryZero() public {
        vm.prank(deployer);
        config.setMinTickMovement(0);
        assertEq(config.minTickMovement(), 0);
    }

    function test_config_setMinTickMovement_negativeValue() public {
        vm.prank(deployer);
        config.setMinTickMovement(-50);
        assertEq(config.minTickMovement(), -50);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: maxSwapSlippageBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setMaxSwapSlippageBps_updatesValue() public {
        vm.prank(deployer);
        config.setMaxSwapSlippageBps(200);
        assertEq(config.maxSwapSlippageBps(), 200);
    }

    function test_config_setMaxSwapSlippageBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("maxSwapSlippageBps", 100, 200);
        config.setMaxSwapSlippageBps(200);
    }

    function test_config_setMaxSwapSlippageBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setMaxSwapSlippageBps(200);
    }

    function test_config_setMaxSwapSlippageBps_boundaryMax() public {
        vm.prank(deployer);
        config.setMaxSwapSlippageBps(10000);
        assertEq(config.maxSwapSlippageBps(), 10000);
    }

    function test_config_setMaxSwapSlippageBps_boundaryZero() public {
        vm.prank(deployer);
        config.setMaxSwapSlippageBps(0);
        assertEq(config.maxSwapSlippageBps(), 0);
    }

    function test_config_setMaxSwapSlippageBps_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setMaxSwapSlippageBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: maxUtilizationBps
    // ═══════════════════════════════════════════════════════════════

    function test_config_setMaxUtilizationBps_updatesValue() public {
        vm.prank(deployer);
        config.setMaxUtilizationBps(9500);
        assertEq(config.maxUtilizationBps(), 9500);
    }

    function test_config_setMaxUtilizationBps_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("maxUtilizationBps", 9000, 9500);
        config.setMaxUtilizationBps(9500);
    }

    function test_config_setMaxUtilizationBps_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setMaxUtilizationBps(9500);
    }

    function test_config_setMaxUtilizationBps_boundaryMax() public {
        vm.prank(deployer);
        config.setMaxUtilizationBps(10000);
        assertEq(config.maxUtilizationBps(), 10000);
    }

    function test_config_setMaxUtilizationBps_boundaryZero() public {
        vm.prank(deployer);
        config.setMaxUtilizationBps(0);
        assertEq(config.maxUtilizationBps(), 0);
    }

    function test_config_setMaxUtilizationBps_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setMaxUtilizationBps(10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: treasury (remaining tests)
    // ═══════════════════════════════════════════════════════════════

    function test_config_setTreasury_boundaryMax() public {
        // max valid address
        address maxAddr = address(type(uint160).max);
        vm.prank(deployer);
        config.setTreasury(maxAddr);
        assertEq(config.treasury(), maxAddr);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: hub
    // ═══════════════════════════════════════════════════════════════

    function test_config_setHub_updatesValue() public {
        vm.prank(deployer);
        config.setHub(alice);
        assertEq(config.hub(), alice);
    }

    function test_config_setHub_emitsEvent() public {
        uint256 oldVal = uint256(uint160(address(hub)));
        uint256 newVal = uint256(uint160(alice));
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.ParamUpdated("hub", oldVal, newVal);
        config.setHub(alice);
    }

    function test_config_setHub_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setHub(alice);
    }

    function test_config_setHub_zeroAddressReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.ZeroAddr.selector);
        config.setHub(address(0));
    }

    function test_config_setHub_boundaryMax() public {
        address maxAddr = address(type(uint160).max);
        vm.prank(deployer);
        config.setHub(maxAddr);
        assertEq(config.hub(), maxAddr);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: keeper
    // ═══════════════════════════════════════════════════════════════

    function test_config_setKeeper_updatesValue() public {
        vm.prank(deployer);
        config.setKeeper(alice, true);
        assertTrue(config.keeper(alice));
    }

    function test_config_setKeeper_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.KeeperSet(alice, true);
        config.setKeeper(alice, true);
    }

    function test_config_setKeeper_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setKeeper(alice, true);
    }

    function test_config_setKeeper_canDisable() public {
        vm.startPrank(deployer);
        config.setKeeper(alice, true);
        assertTrue(config.keeper(alice));
        config.setKeeper(alice, false);
        assertFalse(config.keeper(alice));
        vm.stopPrank();
    }

    function test_config_setKeeper_multipleKeepers() public {
        vm.startPrank(deployer);
        config.setKeeper(alice, true);
        config.setKeeper(bob, true);
        assertTrue(config.keeper(alice));
        assertTrue(config.keeper(bob));
        vm.stopPrank();
    }

    function test_config_setKeeper_zeroAddress() public {
        // Zero address keeper — contract does not prevent it
        vm.prank(deployer);
        config.setKeeper(address(0), true);
        assertTrue(config.keeper(address(0)));
    }

    // ═══════════════════════════════════════════════════════════════
    //  SETTER: swapRouter
    // ═══════════════════════════════════════════════════════════════

    function test_config_setSwapRouter_updatesValue() public {
        vm.prank(deployer);
        config.setSwapRouter(alice, true);
        assertTrue(config.swapRouter(alice));
    }

    function test_config_setSwapRouter_emitsEvent() public {
        vm.prank(deployer);
        vm.expectEmit(true, false, false, true);
        emit IAzothConfig.SwapRouterSet(alice, true);
        config.setSwapRouter(alice, true);
    }

    function test_config_setSwapRouter_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setSwapRouter(alice, true);
    }

    function test_config_setSwapRouter_canDisable() public {
        vm.startPrank(deployer);
        config.setSwapRouter(alice, true);
        assertTrue(config.swapRouter(alice));
        config.setSwapRouter(alice, false);
        assertFalse(config.swapRouter(alice));
        vm.stopPrank();
    }

    function test_config_setSwapRouter_multipleRouters() public {
        vm.startPrank(deployer);
        config.setSwapRouter(alice, true);
        config.setSwapRouter(bob, true);
        assertTrue(config.swapRouter(alice));
        assertTrue(config.swapRouter(bob));
        vm.stopPrank();
    }

    function test_config_setSwapRouter_zeroAddress() public {
        vm.prank(deployer);
        config.setSwapRouter(address(0), true);
        assertTrue(config.swapRouter(address(0)));
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL MANAGEMENT: setPoolRanges
    // ═══════════════════════════════════════════════════════════════

    function test_config_setPoolRanges_updatesValues() public {
        vm.prank(deployer);
        config.setPoolRanges(poolId, 6000, 3000, 500);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.wideRangeTicks, 6000);
        assertEq(p.baseRangeTicks, 3000);
        assertEq(p.limitRangeTicks, 500);
    }

    function test_config_setPoolRanges_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setPoolRanges(poolId, 6000, 3000, 500);
    }

    function test_config_setPoolRanges_nonexistentPoolReverts() public {
        bytes32 fakeId = keccak256("FAKE");
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolNotFound.selector);
        config.setPoolRanges(fakeId, 6000, 3000, 500);
    }

    function test_config_setPoolRanges_wideAlignmentReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.WideTickAlign.selector);
        config.setPoolRanges(poolId, 6001, 3000, 500);
    }

    function test_config_setPoolRanges_baseAlignmentReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.BaseTickAlign.selector);
        config.setPoolRanges(poolId, 6000, 3001, 500);
    }

    function test_config_setPoolRanges_limitAlignmentReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.LimitTickAlign.selector);
        config.setPoolRanges(poolId, 6000, 3000, 501);
    }

    function test_config_setPoolRanges_wideGtBaseReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.WideGtBase.selector);
        config.setPoolRanges(poolId, 3000, 3000, 500);
    }

    function test_config_setPoolRanges_baseGtLimitReverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.BaseGtLimit.selector);
        config.setPoolRanges(poolId, 6000, 500, 500);
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL MANAGEMENT: setPoolWideWeight
    // ═══════════════════════════════════════════════════════════════

    function test_config_setPoolWideWeight_updatesValue() public {
        vm.prank(deployer);
        config.setPoolWideWeight(poolId, 5000);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.wideWeightBps, 5000);
    }

    function test_config_setPoolWideWeight_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setPoolWideWeight(poolId, 5000);
    }

    function test_config_setPoolWideWeight_nonexistentPoolReverts() public {
        bytes32 fakeId = keccak256("FAKE");
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolNotFound.selector);
        config.setPoolWideWeight(fakeId, 5000);
    }

    function test_config_setPoolWideWeight_boundaryMax() public {
        vm.prank(deployer);
        config.setPoolWideWeight(poolId, 10000);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.wideWeightBps, 10000);
    }

    function test_config_setPoolWideWeight_boundaryZero() public {
        vm.prank(deployer);
        config.setPoolWideWeight(poolId, 0);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.wideWeightBps, 0);
    }

    function test_config_setPoolWideWeight_overflowProtection() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.OutOfBounds.selector);
        config.setPoolWideWeight(poolId, 10001);
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL MANAGEMENT: setPoolFeeds
    // ═══════════════════════════════════════════════════════════════

    function test_config_setPoolFeeds_updatesValues() public {
        vm.prank(deployer);
        config.setPoolFeeds(poolId, alice, bob);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.feedVolatile, alice);
        assertEq(p.feedStable, bob);
    }

    function test_config_setPoolFeeds_onlyAdmin() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.setPoolFeeds(poolId, alice, bob);
    }

    function test_config_setPoolFeeds_nonexistentPoolReverts() public {
        bytes32 fakeId = keccak256("FAKE");
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolNotFound.selector);
        config.setPoolFeeds(fakeId, alice, bob);
    }

    function test_config_setPoolFeeds_zeroAddressesAllowed() public {
        vm.prank(deployer);
        config.setPoolFeeds(poolId, address(0), address(0));
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.feedVolatile, address(0));
        assertEq(p.feedStable, address(0));
    }

    // ═══════════════════════════════════════════════════════════════
    //  READ: getPoolIdAt out-of-bounds
    // ═══════════════════════════════════════════════════════════════

    function test_config_getPoolIdAt_outOfBoundsReverts() public {
        vm.expectRevert();
        config.getPoolIdAt(999);
    }

    function test_config_getPoolIdAt_validIndex() public view {
        bytes32 id = config.getPoolIdAt(0);
        assertEq(id, poolId);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PAUSE TESTS
    // ═══════════════════════════════════════════════════════════════

    function test_config_pause_onlyGuardian() public {
        vm.prank(attacker);
        vm.expectRevert();
        config.pause();
    }

    function test_config_unpause_onlyAdmin() public {
        vm.prank(deployer);
        config.pause();

        vm.prank(attacker);
        vm.expectRevert();
        config.unpause();
    }

    function test_config_pause_unpause_cycle() public {
        vm.startPrank(deployer);
        config.pause();
        config.unpause();
        vm.stopPrank();
    }
}
