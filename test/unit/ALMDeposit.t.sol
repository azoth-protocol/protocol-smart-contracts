// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";

contract ALMDepositTest is AzothTestBase {
    // Tiny seed amounts (just above seedLock = 1e12)
    uint256 constant SEED_WETH = 0.0001 ether; // 1e14
    uint256 constant SEED_USDC = 300_000; // 0.3 USDC

    function _seedALM() internal {
        vm.startPrank(deployer);
        IERC20(WETH).approve(address(alm), SEED_WETH);
        IERC20(USDC).approve(address(alm), SEED_USDC);
        alm.addLiquidity(SEED_WETH, SEED_USDC, 0, 0, deployer);
        vm.stopPrank();
    }

    function test_firstDeposit_1WETH() public {
        _seedALM();

        // Supply USDC to CDP so the vault can borrow
        _supplyUsdc(carol, 100_000e6);

        uint256 wethAmount = 1 ether;
        uint256 wethBefore = IERC20(WETH).balanceOf(alice);

        // Deposit through Hub -> Vault -> ALM
        _openPosition(alice, wethAmount);

        // Alice receives vault shares
        uint256 vaultShares = vault.balanceOf(alice);
        assertGt(vaultShares, 0, "alice receives vault shares");

        // WETH deducted from alice
        assertEq(IERC20(WETH).balanceOf(alice), wethBefore - wethAmount, "WETH deducted");

        // Liquidity deployed into Uniswap ranges
        (uint256 totalA, uint256 totalB) = alm.totalHoldings();
        assertGt(totalA + totalB, 0, "liquidity deployed into ranges");
    }
}
