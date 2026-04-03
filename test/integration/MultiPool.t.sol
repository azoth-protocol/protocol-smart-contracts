// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { AzothConfig } from "../../src/core/registry/AzothConfig.sol";

contract MultiPoolTest is AzothTestBase {
    // ─── Test: duplicate pool registration reverts ──────────────────
    function test_registerDuplicatePool_reverts() public {
        vm.prank(deployer);
        vm.expectRevert(AzothConfig.PoolExists.selector);
        config.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: address(0xdead),
                lending: address(0xbeef),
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

    // ─── Test: poolList tracks registered pool ─────────────────────
    function test_poolListContainsRegistered() public view {
        uint256 count = config.getPoolCount();
        assertEq(count, 1, "should have exactly 1 pool");
        assertEq(config.getPoolIdAt(0), poolId, "poolId mismatch at index 0");
    }

    // ─── Test: getAllPoolIds returns correct array ──────────────────
    function test_getAllPoolIds_returnsCorrectArray() public view {
        bytes32[] memory ids = config.getAllPoolIds();
        assertEq(ids.length, 1);
        assertEq(ids[0], poolId);
    }

    // ─── Test: engineToPool reverse mapping ────────────────────────
    function test_engineToPoolReverseMapping() public view {
        bytes32 mapped = config.engineToPool(address(alm));
        assertEq(mapped, poolId, "engine -> poolId mismatch");
    }

    // ─── Test: lendingToPool reverse mapping ───────────────────────
    function test_lendingToPoolReverseMapping() public view {
        bytes32 mapped = config.lendingToPool(address(cdp));
        assertEq(mapped, poolId, "lending -> poolId mismatch");
    }

    // ─── Test: getPool returns correct entry fields ────────────────
    function test_getPoolReturnsCorrectEntry() public view {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.engine, address(alm));
        assertEq(p.lending, address(cdp));
        assertEq(p.uniPool, UNI_POOL);
        assertEq(p.volatile, WETH);
        assertEq(p.stable, USDC);
        assertEq(p.feedVolatile, FEED_ETH_USD);
        assertEq(p.feedStable, FEED_USDC_USD);
        assertEq(p.wideRangeTicks, WIDE_RANGE_TICKS);
        assertEq(p.baseRangeTicks, BASE_RANGE_TICKS);
        assertEq(p.limitRangeTicks, LIMIT_RANGE_TICKS);
        assertEq(p.wideWeightBps, WIDE_WEIGHT_BPS);
        assertTrue(p.live, "pool should be live");
    }

    // ─── Test: separate CDP per pool (only one pool's CDP tracked) ─
    function test_separateCDPperPool() public view {
        // Confirm pool entry engine/lending match deployed contracts
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        assertEq(p.engine, address(alm), "engine mismatch");
        assertEq(p.lending, address(cdp), "lending mismatch");

        // Non-existent poolId should return zero-address entries
        bytes32 fakePoolId = keccak256(abi.encodePacked(address(0xdead)));
        IAzothConfig.PoolEntry memory empty = config.getPool(fakePoolId);
        assertEq(empty.engine, address(0), "fake pool should have no engine");
        assertEq(empty.lending, address(0), "fake pool should have no lending");
    }
}
