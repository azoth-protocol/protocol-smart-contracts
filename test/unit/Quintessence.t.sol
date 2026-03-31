// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { Quintessence } from "../../src/router/Quintessence.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IAthanor } from "../../src/interfaces/IAthanor.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";
import { BaseTest } from "../helpers/BaseTest.sol";

/// @title Quintessence Tests
/// @notice Verifies the periphery router routes correctly to registered pools.
contract QuintessenceTest is BaseTest {
    Quintessence router;
    uint256 poolId;

    function setUp() public override {
        super.setUp();

        router = Quintessence(address(new ERC1967Proxy(address(new Quintessence()), abi.encodeCall(Quintessence.initialize, (owner)))));

        poolId = router.registerPool(address(vault));
    }

    // ═══════════════════════════════════════════════════════════
    //                     ADMIN
    // ═══════════════════════════════════════════════════════════

    function test_registerPool_assignsId() public view {
        assertEq(poolId, 0);
        assertEq(router.poolCount(), 1);
        assertEq(router.getPool(0).vault, address(vault));
        assertTrue(router.getPool(0).active);
    }

    function test_registerSecondPool_incrementsId() public {
        // Deploy a second independent vault (reuse same dependencies for simplicity)
        uint256 id2 = router.registerPool(address(vault));
        assertEq(id2, 1);
        assertEq(router.poolCount(), 2);
    }

    function test_deactivatePool_blocksDeposit() public {
        router.deactivatePool(poolId);
        assertFalse(router.getPool(poolId).active);

        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        vm.expectRevert(AzothErrors.PoolDeactivated.selector);
        router.deposit(poolId, 1e18, alice);
        vm.stopPrank();
    }

    function test_invalidPoolId_reverts() public {
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        vm.expectRevert(AzothErrors.InvalidPool.selector);
        router.deposit(99, 1e18, alice);
        vm.stopPrank();
    }

    function test_setAllowedSwapper_calledDirectlyOnVault() public {
        // Swapper whitelisting is managed directly on the vault by the vault owner, not through the router.
        address fakeSwapper = address(0xDEAD);
        vault.setAllowedSwapper(fakeSwapper, true);
        assertTrue(vault.allowedSwappers(fakeSwapper));

        vault.setAllowedSwapper(fakeSwapper, false);
        assertFalse(vault.allowedSwappers(fakeSwapper));
    }

    // ═══════════════════════════════════════════════════════════
    //                     DEPOSIT
    // ═══════════════════════════════════════════════════════════

    function test_deposit_viaRouter() public {
        deal(WETH, alice, 1e18);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        uint256 shares = router.deposit(poolId, 1e18, alice);
        vm.stopPrank();

        assertGt(shares, 0, "Should mint shares");
        assertEq(vault.balanceOf(alice), shares);
    }

    function test_deposit_routerHoldsNoTokens() public {
        deal(WETH, alice, 1e18);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        router.deposit(poolId, 1e18, alice);
        vm.stopPrank();

        assertEq(IERC20(WETH).balanceOf(address(router)), 0, "Router should hold no WETH");
        assertEq(IERC20(USDC).balanceOf(address(router)), 0, "Router should hold no USDC");
    }

    function test_deposit_receiverGetsShares() public {
        address beneficiary = address(0xBEEF);
        deal(WETH, alice, 1e18);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        uint256 shares = router.deposit(poolId, 1e18, beneficiary);
        vm.stopPrank();

        assertEq(vault.balanceOf(beneficiary), shares);
        assertEq(vault.balanceOf(alice), 0, "Alice keeps no shares (sent to beneficiary)");
    }

    // ═══════════════════════════════════════════════════════════
    //                     REDEEM
    // ═══════════════════════════════════════════════════════════

    function test_redeem_viaRouter() public {
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        uint256 shares = router.deposit(poolId, 1e18, alice);

        // Approve router to spend vault shares on alice's behalf
        IERC20(address(vault)).approve(address(router), shares);
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);
        router.redeem(poolId, shares, alice);
        vm.stopPrank();

        uint256 wethAfter = IERC20(WETH).balanceOf(alice);
        assertGt(wethAfter - wethBefore, 0.99e18, "Should get back ~1 WETH");
    }

    function test_redeem_routerHoldsNoTokens() public {
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        uint256 shares = router.deposit(poolId, 1e18, alice);
        IERC20(address(vault)).approve(address(router), shares);
        router.redeem(poolId, shares, alice);
        vm.stopPrank();

        assertEq(IERC20(WETH).balanceOf(address(router)), 0);
        assertEq(IERC20(USDC).balanceOf(address(router)), 0);
    }

    // ═══════════════════════════════════════════════════════════
    //                    CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    function test_addCollateral_viaRouter() public {
        deal(WETH, alice, 2e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 2e18);
        router.deposit(poolId, 1e18, alice);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 sharesBefore = vault.balanceOf(alice);

        // Add 1 WETH + 2000 USDC as collateral (no borrowing)
        deal(USDC, alice, 2000e6);
        IERC20(USDC).approve(address(router), 2000e6);
        router.addCollateral(poolId, 1e18, 2000e6);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        uint256 sharesAfter = vault.balanceOf(alice);

        assertGt(crAfter, crBefore, "CR should improve after adding collateral without debt");
        assertGt(sharesAfter, sharesBefore, "Alice should receive new shares");
        assertEq(IERC20(WETH).balanceOf(address(router)), 0, "Router holds no WETH");
        assertEq(IERC20(USDC).balanceOf(address(router)), 0, "Router holds no USDC");
    }

    function test_repayDebt_viaRouter() public {
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        router.deposit(poolId, 1e18, alice);
        vm.stopPrank();

        deal(USDC, alice, 1000e6);
        vm.startPrank(alice);
        IERC20(USDC).approve(address(router), 1000e6);

        uint256 crBefore = vault.getCollateralRatio();
        uint256 debtBefore = cdp.debtOf(address(vault));
        uint256 sharesBefore = vault.balanceOf(alice);

        router.repayDebt(poolId, 1000e6);
        vm.stopPrank();

        assertGt(vault.getCollateralRatio(), crBefore, "CR should improve");
        assertLt(cdp.debtOf(address(vault)), debtBefore, "Debt should decrease");
        assertGt(vault.balanceOf(alice), sharesBefore, "Alice should receive new shares");
        assertEq(IERC20(USDC).balanceOf(address(router)), 0, "Router holds no USDC");
    }

    // ═══════════════════════════════════════════════════════════
    //                       VIEWS
    // ═══════════════════════════════════════════════════════════

    function test_views_returnCorrectData() public view {
        assertEq(router.poolAsset(poolId), WETH);
        assertEq(router.poolStable(poolId), USDC);
        assertGt(router.getCollateralRatio(poolId), 0);
    }

    function test_previewDeposit_matchesVault() public view {
        uint256 routerPreview = router.previewDeposit(poolId, 1e18);
        uint256 vaultPreview = vault.previewDeposit(1e18);
        assertEq(routerPreview, vaultPreview);
    }

    function test_getUserPosition_viaRouter() public {
        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 1e18);
        router.deposit(poolId, 1e18, alice);
        vm.stopPrank();

        IAthanor.UserPosition memory pos = router.getUserPosition(poolId, alice);
        assertGt(pos.shares, 0);
        assertGt(pos.equityUSD, 0);
        assertGt(pos.proportionalDebt, 0);
    }

    // ═══════════════════════════════════════════════════════════
    //                   MULTIPLE POOLS
    // ═══════════════════════════════════════════════════════════

    function test_multiPool_deposit_routesToCorrectVault() public {
        // Register same vault as a second pool (demonstrates routing concept)
        uint256 poolId2 = router.registerPool(address(vault));
        assertEq(poolId2, 1);

        deal(WETH, alice, 2e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(router), 2e18);

        uint256 shares0 = router.deposit(poolId, 1e18, alice);
        uint256 shares1 = router.deposit(poolId2, 1e18, alice);
        vm.stopPrank();

        // Both pool vaults are the same address, so shares add up
        assertGt(shares0, 0);
        assertGt(shares1, 0);
        assertEq(router.getPool(poolId).vault, router.getPool(poolId2).vault);
    }
}
