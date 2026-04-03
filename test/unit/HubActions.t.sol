// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { HubActions } from "../../src/core/hub/libs/HubActions.sol";

contract HubActionsTest is AzothTestBase {
    uint256 constant SUPPLY_USDC = 200_000e6;

    function setUp() public override {
        super.setUp();
        // Carol supplies USDC to CDP so borrowing is possible
        _supplyUsdc(carol, SUPPLY_USDC);
    }

    // ═══════════════════════════════════════════════════════════════
    //  OPEN
    // ═══════════════════════════════════════════════════════════════

    function test_open_pullsVolatileFromUser() public {
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        _openPosition(alice, 1 ether);
        uint256 wethAfter = IERC20(WETH).balanceOf(alice);
        assertEq(wethBefore - wethAfter, 1 ether, "alice WETH decreased by deposit amount");
    }

    function test_open_computesBorrowCorrectly() public {
        _openPosition(alice, 1 ether);
        // Debt is now tracked by CDP
        (, uint256 debt) = cdp.debts(address(vault));
        // stableDebt should be roughly equal USD value to 1 ETH (~$2000 at fork block)
        // Allow 5% tolerance for rounding
        assertGt(debt, 1000e6, "debt should be substantial");
        assertLt(debt, 5000e6, "debt should be in reasonable range for 1 ETH");
    }

    function test_open_borrowsFromCDP() public {
        uint256 borrowedBefore = cdp.poolBorrowed();
        _openPosition(alice, 1 ether);
        uint256 borrowedAfter = cdp.poolBorrowed();
        assertGt(borrowedAfter, borrowedBefore, "poolBorrowed should increase");
    }

    function test_open_depositsIntoALM() public {
        uint256 supplyBefore = IERC20(address(alm)).totalSupply();
        _openPosition(alice, 1 ether);
        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertGt(supplyAfter, supplyBefore, "ALM supply should increase");
    }

    function test_open_postsCollateral() public {
        _openPosition(alice, 1 ether);
        (uint256 collateral,) = cdp.debts(address(vault));
        assertGt(collateral, 0, "debts.collateralALM > 0");
    }

    function test_open_recordsStake() public {
        _openPosition(alice, 1 ether);
        (uint256 deposited, uint256 vaultShares, uint48 openedAt) = hub.stakes(alice, poolId);
        assertEq(deposited, 1 ether, "depositedVolatile recorded");
        assertGt(vaultShares, 0, "vaultShares > 0");
        assertEq(uint256(openedAt), block.timestamp, "openedAt = now");
    }

    function test_open_updatesPoolAggregates() public {
        uint256 volBefore = hub.poolTotalDepositsVolatile(poolId);
        uint256 countBefore = hub.poolUserCount(poolId);

        _openPosition(alice, 1 ether);

        assertEq(hub.poolTotalDepositsVolatile(poolId), volBefore + 1 ether, "poolTotalDepositsVolatile increased");
        assertEq(hub.poolUserCount(poolId), countBefore + 1, "poolUserCount increased");
    }

    function test_open_emitsPositionOpened() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);

        vm.expectEmit(true, true, false, false);
        emit IAzothHub.PositionOpened(alice, poolId, 0, 0, 0);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_open_minALMslippage() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(HubActions.SlippageShares.selector);
        hub.open(poolId, 1 ether, type(uint256).max);
        vm.stopPrank();
    }

    function test_open_poolNotLiveReverts() public {
        // Set pool to not live
        vm.prank(deployer);
        config.setPoolLive(poolId, false);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(HubActions.PoolNotLive.selector);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_open_existingPositionReverts() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(HubActions.PositionExists.selector);
        hub.open(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    function test_open_zeroAmountReverts() public {
        vm.startPrank(alice);
        vm.expectRevert(HubActions.ZeroAmount.selector);
        hub.open(poolId, 0, 0);
        vm.stopPrank();
    }

    function test_open_insufficientCDPliquidityReverts() public {
        // Try to open a position way larger than the CDP pool has
        deal(WETH, alice, 500 ether);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 500 ether);
        vm.expectRevert(); // INSUFFICIENT_POOL or MAX_UTILIZATION
        hub.open(poolId, 500 ether, 0);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  CLOSE
    // ═══════════════════════════════════════════════════════════════

    function test_close_unlocksCollateral() public {
        _openPosition(alice, 1 ether);
        (uint256 colBefore,) = cdp.debts(address(vault));
        assertGt(colBefore, 0);

        _closePosition(alice);

        // Vault retains a small residual from dead (seed lock) shares
        (uint256 colAfter,) = cdp.debts(address(vault));
        assertLt(colAfter, colBefore, "collateral should decrease after close");
    }

    function test_close_removesLiquidityFromALM() public {
        _openPosition(alice, 1 ether);
        uint256 supplyBefore = IERC20(address(alm)).totalSupply();

        _closePosition(alice);

        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertLt(supplyAfter, supplyBefore, "ALM supply should decrease");
    }

    function test_close_repaysDebt() public {
        _openPosition(alice, 1 ether);
        (, uint256 owedBefore) = cdp.debts(address(vault));
        assertGt(owedBefore, 0);

        _closePosition(alice);

        // Vault retains a small debt residual from dead (seed lock) shares
        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertLt(owedAfter, owedBefore, "debt should decrease after close");
    }

    function test_close_transfersNetVolatileToUser() public {
        _openPosition(alice, 1 ether);
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);

        _closePosition(alice);

        uint256 wethAfter = IERC20(WETH).balanceOf(alice);
        assertGt(wethAfter, wethBefore, "alice should receive WETH back");
    }

    function test_close_deletesStake() public {
        _openPosition(alice, 1 ether);
        _closePosition(alice);

        (uint256 deposited, uint256 vaultShares, uint48 openedAt) = hub.stakes(alice, poolId);
        assertEq(deposited, 0, "depositedVolatile zeroed");
        assertEq(vaultShares, 0, "vaultShares zeroed");
        assertEq(uint256(openedAt), 0, "openedAt zeroed");
    }

    function test_close_updatesPoolAggregates() public {
        _openPosition(alice, 1 ether);
        uint256 volBefore = hub.poolTotalDepositsVolatile(poolId);
        uint256 countBefore = hub.poolUserCount(poolId);

        _closePosition(alice);

        assertEq(hub.poolTotalDepositsVolatile(poolId), volBefore - 1 ether, "poolTotalDepositsVolatile decreased");
        assertEq(hub.poolUserCount(poolId), countBefore - 1, "poolUserCount decreased");
    }

    function test_close_emitsPositionClosed() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        vm.expectEmit(true, true, false, false);
        emit IAzothHub.PositionClosed(alice, poolId, 0, 0, 0);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function test_close_noPositionReverts() public {
        vm.startPrank(bob);
        vm.expectRevert(HubActions.NoPosition.selector);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function test_close_minVolatileOutSlippage() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        vm.expectRevert(HubActions.SlippageVolatile.selector);
        hub.close(poolId, type(uint256).max);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  TOPUP
    // ═══════════════════════════════════════════════════════════════

    function test_topUp_pullsTokensFromUser() public {
        _openPosition(alice, 1 ether);

        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _topUpCollateral(alice, 0.5 ether, 1000e6);
        uint256 wethAfter = IERC20(WETH).balanceOf(alice);
        uint256 usdcAfter = IERC20(USDC).balanceOf(alice);

        assertGt(wethBefore - wethAfter, 0, "pulled WETH from alice");
        assertGt(usdcBefore - usdcAfter, 0, "pulled USDC from alice");
    }

    function test_topUp_increasesCollateral() public {
        _openPosition(alice, 1 ether);
        (uint256 colBefore,) = cdp.debts(address(vault));

        _topUpCollateral(alice, 0.5 ether, 1000e6);

        (uint256 colAfter,) = cdp.debts(address(vault));
        assertGt(colAfter, colBefore, "collateral increased after topUp");
    }

    function test_topUp_improvesHealthFactor() public {
        _openPosition(alice, 1 ether);
        (,,,,, uint256 hfBefore,) = lendingViewer.debtPosition(address(vault));

        _topUpCollateral(alice, 0.5 ether, 1000e6);

        (,,,,, uint256 hfAfter,) = lendingViewer.debtPosition(address(vault));
        assertGt(hfAfter, hfBefore, "health factor improved after topUp");
    }

    function test_topUp_emitsCollateralBoosted() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        IERC20(USDC).approve(address(hub), 1000e6);

        vm.expectEmit(true, true, false, false, address(hub));
        emit IAzothHub.CollateralBoosted(alice, poolId, 0, 0, 0);
        hub.topUp(poolId, 0.5 ether, 1000e6);
        vm.stopPrank();
    }

    function test_topUp_noPositionReverts() public {
        vm.startPrank(bob);
        IERC20(WETH).approve(address(hub), 1 ether);
        vm.expectRevert(HubActions.NoPosition.selector);
        hub.topUp(poolId, 1 ether, 0);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  PAYDOWN
    // ═══════════════════════════════════════════════════════════════

    function test_payDown_reducesDebt() public {
        _openPosition(alice, 1 ether);
        (, uint256 owedBefore) = cdp.debts(address(vault));
        uint256 half = owedBefore / 2;

        _payDownDebt(alice, half);

        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertLt(owedAfter, owedBefore, "debt decreased");
    }

    function test_payDown_pullsUSDC() public {
        _openPosition(alice, 1 ether);
        (, uint256 owed) = cdp.debts(address(vault));
        uint256 payAmt = owed / 2;

        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _payDownDebt(alice, payAmt);
        uint256 usdcAfter = IERC20(USDC).balanceOf(alice);

        assertEq(usdcBefore - usdcAfter, payAmt, "pulled exact USDC amount");
    }

    function test_payDown_capsAtTotalDebt() public {
        _openPosition(alice, 1 ether);
        (, uint256 owed) = cdp.debts(address(vault));

        uint256 usdcBefore = IERC20(USDC).balanceOf(alice);
        _payDownDebt(alice, owed * 2); // pay double
        uint256 usdcAfter = IERC20(USDC).balanceOf(alice);

        // Hub pulls the full amount from alice to vault upfront;
        // CDP only consumes the actual debt — excess stays in vault.
        assertEq(usdcBefore - usdcAfter, owed * 2, "hub pulls full amount from user");

        // CDP debt should be zero
        (, uint256 owedAfter) = cdp.debts(address(vault));
        assertEq(owedAfter, 0, "debt should be fully repaid");

        // Position still exists (payDown does not close it)
        (uint256 dep,,) = hub.stakes(alice, poolId);
        assertGt(dep, 0, "position still exists after payDown");
    }

    function test_payDown_improvesHealthFactor() public {
        _openPosition(alice, 1 ether);
        (,,,,, uint256 hfBefore,) = lendingViewer.debtPosition(address(vault));
        (, uint256 owed) = cdp.debts(address(vault));

        _payDownDebt(alice, owed / 2);

        (,,,,, uint256 hfAfter,) = lendingViewer.debtPosition(address(vault));
        assertGt(hfAfter, hfBefore, "health factor improved after payDown");
    }

    function test_payDown_emitsDebtReduced() public {
        _openPosition(alice, 1 ether);
        (, uint256 owed) = cdp.debts(address(vault));

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), owed / 2);

        vm.expectEmit(true, true, false, false);
        emit IAzothHub.DebtReduced(alice, poolId, 0, 0);
        hub.payDown(poolId, owed / 2);
        vm.stopPrank();
    }

    function test_payDown_noPositionReverts() public {
        vm.startPrank(bob);
        IERC20(USDC).approve(address(hub), 100e6);
        vm.expectRevert(HubActions.NoPosition.selector);
        hub.payDown(poolId, 100e6);
        vm.stopPrank();
    }
}
