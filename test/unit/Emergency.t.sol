// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";

contract EmergencyTest is AzothTestBase {
    function test_pause_alm_blocksDeposits() public {
        vm.prank(deployer); // or whoever has guardian/admin role
        alm.pause();

        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 3000e6);
        vm.expectRevert(); // EnforcedPause
        alm.addLiquidity(1 ether, 3000e6, 0, 0, alice);
        vm.stopPrank();
    }

    function test_pause_alm_allowsWithdrawals() public {
        _supplyUsdc(carol, 200_000e6);
        // Deposit first
        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 3000e6);
        alm.addLiquidity(1 ether, 3000e6, 0, 0, alice);
        vm.stopPrank();

        // Pause
        vm.prank(deployer);
        alm.pause();

        // Withdraw should still work (removeLiquidity is not whenNotPaused)
        uint256 bal = IERC20(address(alm)).balanceOf(alice);
        vm.prank(alice);
        alm.removeLiquidity(bal, 0, 0, alice);
    }

    function test_emergency_exitPool() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        // Guardian calls emergency exit
        vm.prank(deployer);
        alm.emergencyExitPool();

        // All liquidity should be removed (positions at 0)
        // Users can still withdraw from idle
    }

    function test_unpause_resumesOperations() public {
        vm.prank(deployer);
        alm.pause();

        vm.prank(deployer);
        alm.unpause();

        // Should work again
        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 3000e6);
        alm.addLiquidity(1 ether, 3000e6, 0, 0, alice);
        vm.stopPrank();
    }
}
