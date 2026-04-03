// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";

contract GasBenchmarkTest is AzothTestBase {
    function setUp() public override {
        super.setUp();
        // Pre-supply CDP
        _supplyUsdc(carol, 200_000e6);
    }

    function test_gas_open() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 1 ether);
        uint256 gasBefore = gasleft();
        hub.open(poolId, 1 ether, 0);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_open", gasUsed);
    }

    function test_gas_close() public {
        _openPosition(alice, 1 ether);
        vm.startPrank(alice);
        uint256 gasBefore = gasleft();
        hub.close(poolId, 0);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_close", gasUsed);
    }

    function test_gas_cdpDeposit() public {
        vm.startPrank(dave);
        IERC20(USDC).approve(address(cdp), 100_000e6);
        uint256 gasBefore = gasleft();
        cdp.deposit(100_000e6, dave);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_cdpDeposit", gasUsed);
    }

    function test_gas_passiveRebalance() public {
        _openPosition(alice, 5 ether);
        _generateFees(500_000e6);
        _pumpPrice(5_000_000e6);
        vm.warp(block.timestamp + 7200);

        vm.prank(keeper);
        uint256 gasBefore = gasleft();
        alm.executeRebalance();
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint("gas_passiveRebalance", gasUsed);
    }

    function test_gas_topUp() public {
        _openPosition(alice, 1 ether);

        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        IERC20(USDC).approve(address(hub), 1000e6);
        uint256 gasBefore = gasleft();
        hub.topUp(poolId, 0.5 ether, 1000e6);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_topUp", gasUsed);
    }

    function test_gas_payDown() public {
        _openPosition(alice, 1 ether);

        (, uint256 owed) = cdp.debts(address(vault));
        uint256 payAmount = owed / 2;

        vm.startPrank(alice);
        IERC20(USDC).approve(address(hub), payAmount);
        uint256 gasBefore = gasleft();
        hub.payDown(poolId, payAmount);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_payDown", gasUsed);
    }

    function test_gas_liquidation() public {
        _openPosition(alice, 1 ether);

        (, uint256 owed) = cdp.debts(address(vault));
        _crashPriceAndOracle(5000 ether, 500e8);

        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), owed / 4);
        uint256 gasBefore = gasleft();
        hub.liquidate(poolId, alice, owed / 4);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_liquidation", gasUsed);
    }

    function test_gas_cdpWithdraw() public {
        vm.startPrank(carol);
        IERC20(USDC).approve(address(cdp), 100_000e6);
        cdp.deposit(100_000e6, carol);

        uint256 shares = IERC20(address(cdp)).balanceOf(carol);
        uint256 gasBefore = gasleft();
        cdp.redeem(shares, carol, carol);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();
        emit log_named_uint("gas_cdpWithdraw", gasUsed);
    }

    function test_gas_harvestFees() public {
        _openPosition(alice, 5 ether);
        _generateFees(1_000_000e6);

        vm.prank(keeper);
        uint256 gasBefore = gasleft();
        cdp.harvestFees();
        uint256 gasUsed = gasBefore - gasleft();
        emit log_named_uint("gas_harvestFees", gasUsed);
    }
}
