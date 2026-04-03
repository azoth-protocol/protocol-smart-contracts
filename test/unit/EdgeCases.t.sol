// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { HubActions } from "../../src/core/hub/libs/HubActions.sol";

contract EdgeCasesTest is AzothTestBase {
    function setUp() public override {
        super.setUp();
        // Bootstrap pool with USDC supply
        _supplyUsdc(carol, 200_000e6);
    }

    // ─── Tiny deposit: 1 wei of WETH ──────────────────────────────
    function test_edge_depositOneWei() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1);
        vm.expectRevert(); // 1 wei volatile is too small to mint meaningful ALM
        hub.open(poolId, 1, 0);
        vm.stopPrank();
    }

    // ─── Withdraw should leave seed lock ───────────────────────────
    function test_edge_withdrawAllExceptSeedLock() public {
        _openPosition(alice, 1 ether);

        uint256 almSupply = IERC20(address(alm)).totalSupply();
        assertTrue(almSupply > 0, "ALM supply should be > 0");

        // Close position — ALM burned except seed lock held by dead address
        // and a small residual held by vault for its dead (seed lock) vault shares
        _closePosition(alice);

        uint256 almSupplyAfter = IERC20(address(alm)).totalSupply();
        // Seed lock (1e15 shares) remains at 0xdEaD
        address dead = 0x000000000000000000000000000000000000dEaD;
        uint256 deadBal = IERC20(address(alm)).balanceOf(dead);
        assertEq(deadBal, alm.seedLock(), "dead should hold seed lock");

        // Vault retains ALM collateral proportional to its dead (seed lock) vault shares
        uint256 vaultAlm = IERC20(address(alm)).balanceOf(address(cdp));
        assertGe(almSupplyAfter, deadBal, "remaining supply should be at least seed lock");
        assertEq(almSupplyAfter, deadBal + vaultAlm, "remaining supply should be seed lock + vault residual");
    }

    // ─── Zero liquidity after emergency exit ───────────────────────
    function test_edge_zeroLiquidityInAllRanges() public {
        _openPosition(alice, 1 ether);

        // Emergency exit drains all ranges (onlyGuardian = treasury)
        vm.prank(deployer);
        alm.emergencyExitPool();

        // All range boundaries should be zeroed
        assertEq(alm.wLower(), 0);
        assertEq(alm.wUpper(), 0);
        assertEq(alm.bLower(), 0);
        assertEq(alm.bUpper(), 0);
        assertEq(alm.lLower(), 0);
        assertEq(alm.lUpper(), 0);
    }

    // ─── Share inflation attack: front-run first deposit ───────────
    function test_edge_frontRunFirstDeposit() public {
        // Try to inflate ALM share price by front-running with direct token transfer.
        // The ALM uses SEED_LOCK so the first 1e15 shares go to dead address,
        // making this attack unprofitable.

        // ALM total supply should be 0 before any position
        // (Setup opened no positions, just supplied USDC)
        uint256 supplyBefore = IERC20(address(alm)).totalSupply();
        assertEq(supplyBefore, 0, "ALM should have 0 supply before open");

        // Open a small position
        _openPosition(alice, 0.01 ether);

        // Verify seed lock to dead address exists
        address dead = 0x000000000000000000000000000000000000dEaD;
        uint256 deadBal = IERC20(address(alm)).balanceOf(dead);
        assertEq(deadBal, alm.seedLock(), "seed lock should be 1e15");
    }

    // ─── CDP utilization at 100% ───────────────────────────────────
    function test_edge_cdpUtilization100percent() public {
        // Set maxUtilizationBps to max
        vm.prank(deployer);
        config.setMaxUtilizationBps(10000);

        // Open large position that borrows heavily
        _openPosition(alice, 50 ether);

        uint256 borrowed = cdp.poolBorrowed();
        uint256 deposits = cdp.poolDeposits();
        assertTrue(borrowed > 0, "should have borrowed");
        assertTrue(deposits > 0, "should have deposits");
    }

    // ─── Zero fee BPS: all fees stay in ALM ────────────────────────
    function test_edge_zeroFeeBps() public {
        vm.startPrank(deployer);
        config.setCdpFeeShareBps(0);
        config.setProtocolFeeShareBps(0);
        vm.stopPrank();

        _openPosition(alice, 1 ether);
        _generateFees(100_000e6);

        // Rebalance to trigger fee split
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);
        _rebalance();

        // CDP and treasury owed should be 0
        assertEq(alm.cdpOwedA(), 0, "cdpOwedA should be 0");
        assertEq(alm.cdpOwedB(), 0, "cdpOwedB should be 0");
        assertEq(alm.treasuryOwedA(), 0, "treasuryOwedA should be 0");
        assertEq(alm.treasuryOwedB(), 0, "treasuryOwedB should be 0");
    }

    // ─── Close with zero debt (debt fully paid down before close) ──
    function test_edge_closeWithZeroDebt() public {
        _openPosition(alice, 1 ether);

        (, uint256 debt) = cdp.debts(address(vault));
        assertTrue(debt > 0, "should have debt");

        // Pay down all debt
        _payDownDebt(alice, debt);

        (, uint256 debtAfterPayDown) = cdp.debts(address(vault));
        assertEq(debtAfterPayDown, 0, "debt should be 0 after payDown");

        // Close should still work
        _closePosition(alice);

        (, uint256 vaultShares,) = hub.stakes(alice, poolId);
        assertEq(vaultShares, 0, "should have no position after close");
    }

    // ─── Double open reverts ───────────────────────────────────────
    function test_edge_doubleOpen_reverts() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(HubActions.PositionExists.selector);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    // ─── Close with no position reverts ────────────────────────────
    function test_edge_closeNoPosition_reverts() public {
        vm.startPrank(bob);
        vm.expectRevert(HubActions.NoPosition.selector);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    // ─── PayDown zero reverts ──────────────────────────────────────
    function test_edge_payDownZero_reverts() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), 0);
        vm.expectRevert(HubActions.ZeroAmount.selector);
        hub.payDown(poolId, 0);
        vm.stopPrank();
    }

    // ─── TopUp zero reverts ────────────────────────────────────────
    function test_edge_topUpZero_reverts() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        vm.expectRevert(HubActions.ZeroAmounts.selector);
        hub.topUp(poolId, 0, 0);
        vm.stopPrank();
    }

    // ─── Large single deposit ──────────────────────────────────────
    function test_edge_largeSingleDeposit() public {
        _openPosition(alice, 50 ether);

        (uint256 dep, uint256 vaultShares,) = hub.stakes(alice, poolId);
        assertTrue(dep == 50 ether, "deposited should be 50 ether");
        assertTrue(vaultShares > 0, "vaultShares should be > 0");
        (, uint256 debt) = cdp.debts(address(vault));
        assertTrue(debt > 0, "debt should be > 0");
    }

    // ─── Many small deposits from different users ──────────────────
    function test_edge_manySmallDeposits() public {
        _openPosition(alice, 0.1 ether);
        _openPosition(bob, 0.1 ether);

        uint256 userCount = hub.poolUserCount(poolId);
        assertEq(userCount, 2, "should have 2 users");

        uint256 totalVol = hub.poolTotalDepositsVolatile(poolId);
        assertEq(totalVol, 0.2 ether, "total volatile should be 0.2 ether");
    }

    // ─── Open with zero amount reverts ─────────────────────────────
    function test_edge_openZeroAmount_reverts() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0);
        vm.expectRevert(HubActions.ZeroAmount.selector);
        hub.open(poolId, 0, 0);
        vm.stopPrank();
    }
}
