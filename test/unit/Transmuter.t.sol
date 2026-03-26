// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { Transmuter } from "../../src/alm/Transmuter.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

contract TransmuterTest is Test {
    Transmuter alm;

    address constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;

    address owner = address(this);
    address keeper = address(0xBEEF);
    address vault;

    // Whale addresses on Arbitrum for token sourcing
    address constant WETH_WHALE = 0x489ee077994B6658eAfA855C308275EAd8097C4A; // Aave v3 pool
    address constant USDC_WHALE = 0x489ee077994B6658eAfA855C308275EAd8097C4A;

    function setUp() public {
        vm.createSelectFork(vm.envString("ARB_RPC_URL"), vm.envUint("FORK_BLOCK_NUMBER"));

        // Deploy ALM behind proxy
        Transmuter impl = new Transmuter();
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(impl),
            abi.encodeCall(
                Transmuter.initialize,
                (
                    POOL,
                    owner,
                    keeper,
                    2230, // baseLowerThreshold
                    2230, // baseUpperThreshold
                    5300, // wideLowerThreshold
                    5300, // wideUpperThreshold
                    490, // limitLowerThreshold
                    490, // limitUpperThreshold
                    100_000, // wideRangeWeight: 10% of 1e6
                    100_000, // cdpFeeShare: 10% of 1e6
                    3600, // period: 1 hour
                    500, // maxTwapDeviation: 500 ticks
                    600, // twapDuration: 10 min
                    type(uint256).max // maxTotalSupply
                )
            )
        );
        alm = Transmuter(address(proxy));

        // For testing, this contract acts as vault
        vault = address(this);
        alm.setVault(vault);
    }

    function _getTokens(uint256 wethAmount, uint256 usdcAmount) internal {
        vm.startPrank(WETH_WHALE);
        if (wethAmount > 0) IERC20(WETH).transfer(address(this), wethAmount);
        if (usdcAmount > 0) IERC20(USDC).transfer(address(this), usdcAmount);
        vm.stopPrank();
    }

    function test_initialize() public view {
        assertEq(address(alm.pool()), POOL);
        assertEq(alm.token0(), WETH);
        assertEq(alm.token1(), USDC);
        assertEq(alm.totalSupply(), 0);
    }

    function test_firstDeposit() public {
        uint256 wethAmt = 1e18; // 1 WETH
        uint256 usdcAmt = 2000e6; // 2000 USDC

        _getTokens(wethAmt, usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);

        (uint256 shares, uint256 used0, uint256 used1) = alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));

        assertGt(shares, 0, "Should mint shares");
        assertGt(alm.totalSupply(), 0, "Total supply should increase");

        emit log_named_decimal_uint("Shares minted", shares, 18);
        emit log_named_decimal_uint("WETH used", used0, 18);
        emit log_named_decimal_uint("USDC used", used1, 6);

        // ALM should have deployed liquidity — check positions
        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        assertGt(total0 + total1, 0, "Should have liquidity deployed");
        emit log_named_decimal_uint("Total WETH in ALM", total0, 18);
        emit log_named_decimal_uint("Total USDC in ALM", total1, 6);
    }

    function test_depositAndWithdraw() public {
        uint256 wethAmt = 1e18;
        uint256 usdcAmt = 2000e6;

        _getTokens(wethAmt, usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);

        (uint256 shares,,) = alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));

        // Record balances before withdraw
        uint256 wethBefore = IERC20(WETH).balanceOf(address(this));
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(this));

        // Withdraw all shares
        (uint256 out0, uint256 out1) = alm.withdraw(shares, 0, 0, address(this));

        uint256 wethAfter = IERC20(WETH).balanceOf(address(this));
        uint256 usdcAfter = IERC20(USDC).balanceOf(address(this));

        assertEq(wethAfter - wethBefore, out0, "WETH mismatch");
        assertEq(usdcAfter - usdcBefore, out1, "USDC mismatch");

        // Should get back roughly what was deposited (minus rounding)
        emit log_named_decimal_uint("WETH returned", out0, 18);
        emit log_named_decimal_uint("USDC returned", out1, 6);

        // ALM should be nearly empty
        assertLt(alm.totalSupply(), 1e3 + 1, "Should only have dead shares");
    }

    function test_rebalance() public {
        uint256 wethAmt = 1e18;
        uint256 usdcAmt = 2000e6;

        _getTokens(wethAmt, usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);

        alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));

        // Warp time past period
        vm.warp(block.timestamp + 3601);

        // Keeper rebalances
        vm.prank(keeper);
        alm.rebalance();

        // Positions should still exist
        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        assertGt(total0 + total1, 0, "Should still have liquidity");

        emit log_named_decimal_uint("Post-rebalance WETH", total0, 18);
        emit log_named_decimal_uint("Post-rebalance USDC", total1, 6);
    }

    function test_rebalance_tooSoon_reverts() public {
        uint256 wethAmt = 1e18;
        uint256 usdcAmt = 2000e6;

        _getTokens(wethAmt, usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));

        // First rebalance is always allowed (lastTimestamp == 0)
        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        // Second rebalance immediately after should fail
        vm.prank(keeper);
        vm.expectRevert(AzothErrors.RebalanceTooSoon.selector);
        alm.rebalance();
    }

    function test_onlyKeeper_canRebalance() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotKeeper.selector);
        alm.rebalance();
    }

    function test_positions_after_firstDeposit() public {
        uint256 wethAmt = 1e18;
        uint256 usdcAmt = 2000e6;

        _getTokens(wethAmt, usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));

        // After first deposit, positions should be at zero ticks (not yet rebalanced)
        // but after rebalance they should be set
        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        int24[2][3] memory pos = alm.getPositions();
        // Wide should be widest
        assertLt(pos[0][0], pos[1][0], "Wide lower should be below base lower");
        assertGt(pos[0][1], pos[1][1], "Wide upper should be above base upper");

        emit log_named_int("Wide lower", pos[0][0]);
        emit log_named_int("Wide upper", pos[0][1]);
        emit log_named_int("Base lower", pos[1][0]);
        emit log_named_int("Base upper", pos[1][1]);
        emit log_named_int("Limit lower", pos[2][0]);
        emit log_named_int("Limit upper", pos[2][1]);
    }
}
