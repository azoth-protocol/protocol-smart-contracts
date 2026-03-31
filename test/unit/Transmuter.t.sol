// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Transmuter Unit Tests
/// @notice Core ALM: initialize, deposit, withdraw, rebalance, positions.
contract TransmuterTest is BaseTest {
    function setUp() public override {
        super.setUp();
        // Allow this contract to call ALM directly for isolated tests
        alm.setVault(address(this));
    }

    function _depositDirect(uint256 wethAmt, uint256 usdcAmt) internal returns (uint256 shares, uint256 used0, uint256 used1) {
        deal(WETH, address(this), wethAmt);
        deal(USDC, address(this), usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        (shares, used0, used1) = alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));
    }

    function test_initialize() public view {
        assertEq(address(alm.pool()), POOL, "Pool address mismatch");
        assertEq(alm.token0(), WETH, "Token0 should be WETH");
        assertEq(alm.token1(), USDC, "Token1 should be USDC");
        assertEq(alm.totalSupply(), 0, "Initial supply should be 0");
    }

    function test_firstDeposit() public {
        (uint256 shares, uint256 used0, uint256 used1) = _depositDirect(1e18, 2000e6);

        assertGt(shares, 1e15, "Should mint meaningful shares for 1 WETH + 2000 USDC");
        assertGt(alm.totalSupply(), shares, "Total supply = shares + dead shares");
        assertEq(alm.balanceOf(address(0xdead)), 1000, "Dead address holds MINIMUM_LIQUIDITY");
        assertGt(used0, 0, "Should use some WETH");
        assertGt(used1, 0, "Should use some USDC");

        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        assertGt(total0, 0.9e18, "ALM should hold ~1 WETH");
        assertGt(total1, 1800e6, "ALM should hold ~2000 USDC");
    }

    function test_depositAndWithdraw() public {
        (uint256 shares,,) = _depositDirect(1e18, 2000e6);

        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));

        (uint256 out0, uint256 out1) = alm.withdraw(shares, 0, 0, address(this));

        uint256 wethAfter = IERC20(WETH).balanceOf(address(this));
        uint256 usdcAfter = IERC20(USDC).balanceOf(address(this));

        assertEq(wethAfter - wethBefore, out0, "WETH balance delta must match out0");
        assertEq(usdcAfter - usdcBefore, out1, "USDC balance delta must match out1");
        assertGt(out0, 0.9e18, "Should get back ~1 WETH (minus rounding)");
        assertGt(out1, 1800e6, "Should get back ~2000 USDC (minus rounding)");
        assertLt(alm.totalSupply(), 1001, "Should only have dead shares remaining");
    }

    function test_rebalance() public {
        _depositDirect(1e18, 2000e6);

        (uint256 t0Before, uint256 t1Before) = alm.getTotalAmounts();

        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        (uint256 t0After, uint256 t1After) = alm.getTotalAmounts();
        assertGt(t0After + t1After, 0, "Should still have liquidity");
        // Rebalance should not lose value (allow 0.1% rounding)
        uint256 valueBefore = t0Before + t1Before;
        uint256 valueAfter = t0After + t1After;
        assertGe(valueAfter * 1000, valueBefore * 999, "Rebalance should not lose >0.1% value");
    }

    function test_rebalance_tooSoon_reverts() public {
        _depositDirect(1e18, 2000e6);

        // First rebalance
        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        // Second rebalance immediately → revert
        vm.prank(keeper);
        vm.expectRevert(AzothErrors.RebalanceTooSoon.selector);
        alm.rebalance();
    }

    function test_onlyKeeper_canRebalance() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotKeeper.selector);
        alm.rebalance();
    }

    function test_positions_after_rebalance() public {
        _depositDirect(1e18, 2000e6);

        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        int24[2][3] memory pos = alm.getPositions();
        int24 tickSpacing = IUniswapV3Pool(POOL).tickSpacing();

        // All positions: lower < upper
        for (uint256 i; i < 3; i++) {
            assertLt(pos[i][0], pos[i][1], "tickLower must be < tickUpper");
            assertEq(pos[i][0] % tickSpacing, 0, "Lower tick not aligned to tickSpacing");
            assertEq(pos[i][1] % tickSpacing, 0, "Upper tick not aligned to tickSpacing");
        }

        // Wide > Base > Limit in range width
        int24 wideRange = pos[0][1] - pos[0][0];
        int24 baseRange = pos[1][1] - pos[1][0];
        int24 limitRange = pos[2][1] - pos[2][0];
        assertGt(wideRange, baseRange, "Wide should be wider than base");
        assertGt(baseRange, limitRange, "Base should be wider than limit");

        // Wide should encompass base
        assertLt(pos[0][0], pos[1][0], "Wide lower should be below base lower");
        assertGt(pos[0][1], pos[1][1], "Wide upper should be above base upper");
    }
}
