// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { Arcanum } from "../../src/cdp/Arcanum.sol";
import { Transmuter } from "../../src/alm/Transmuter.sol";
import { Pythia } from "../../src/oracle/Pythia.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

contract ArcanumTest is Test {
    Arcanum cdp;
    Transmuter alm;
    Pythia oracle;

    address constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;
    address constant WHALE = 0x489ee077994B6658eAfA855C308275EAd8097C4A;

    address owner = address(this);
    address supplier = address(0xCAFE);
    address vault = address(0xBEEF);

    function setUp() public {
        vm.createSelectFork(vm.envString("ARB_RPC_URL"), vm.envUint("FORK_BLOCK_NUMBER"));

        // Deploy Oracle
        Pythia oracleImpl = new Pythia();
        oracle = Pythia(address(new ERC1967Proxy(address(oracleImpl), abi.encodeCall(Pythia.initialize, (owner)))));
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        // Deploy ALM
        Transmuter almImpl = new Transmuter();
        alm = Transmuter(
            address(
                new ERC1967Proxy(
                    address(almImpl),
                    abi.encodeCall(
                        Transmuter.initialize, (POOL, owner, owner, 2230, 2230, 5300, 5300, 490, 490, 100_000, 100_000, 3600, 500, 600, type(uint256).max)
                    )
                )
            )
        );
        alm.setVault(address(this)); // test contract acts as vault for ALM

        // Deploy CDP
        Arcanum cdpImpl = new Arcanum();
        cdp = Arcanum(address(new ERC1967Proxy(address(cdpImpl), abi.encodeCall(Arcanum.initialize, (USDC, address(alm), address(oracle), 6, 1.3e18, owner)))));
        cdp.setAuthorizedBorrower(vault, true);

        // Seed the ALM with some liquidity so shares have value
        _seedALM();
    }

    function _seedALM() internal {
        uint256 wethAmt = 1e18;
        uint256 usdcAmt = 2000e6;
        vm.startPrank(WHALE);
        IERC20(WETH).transfer(address(this), wethAmt);
        IERC20(USDC).transfer(address(this), usdcAmt);
        vm.stopPrank();
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        alm.deposit(wethAmt, usdcAmt, 0, 0, address(this));
    }

    function _getUSDC(address to, uint256 amount) internal {
        vm.prank(WHALE);
        IERC20(USDC).transfer(to, amount);
    }

    function test_supply() public {
        _getUSDC(supplier, 10_000e6);

        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        vm.stopPrank();

        assertEq(cdp.totalSupplied(), 10_000e6);
        assertEq(cdp.suppliedAmount(supplier), 10_000e6);
        assertEq(cdp.availableLiquidity(), 10_000e6);
    }

    function test_borrow() public {
        // Supply first
        _getUSDC(supplier, 10_000e6);
        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        vm.stopPrank();

        // Vault borrows
        uint256 vaultBalBefore = IERC20(USDC).balanceOf(vault);
        vm.prank(vault);
        cdp.borrow(3000e6);

        assertEq(cdp.debtOf(vault), 3000e6);
        assertEq(cdp.availableLiquidity(), 7000e6);
        assertEq(IERC20(USDC).balanceOf(vault) - vaultBalBefore, 3000e6);
    }

    function test_repay() public {
        _getUSDC(supplier, 10_000e6);
        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        vm.stopPrank();

        vm.prank(vault);
        cdp.borrow(3000e6);

        // Repay
        _getUSDC(vault, 1000e6); // extra for repayment
        vm.startPrank(vault);
        IERC20(USDC).approve(address(cdp), 3000e6);
        cdp.repay(3000e6);
        vm.stopPrank();

        assertEq(cdp.debtOf(vault), 0);
        assertEq(cdp.availableLiquidity(), 10_000e6);
    }

    function test_postAndWithdrawCollateral() public {
        // Transfer some ALM shares to vault
        uint256 almShares = alm.balanceOf(address(this));
        alm.transfer(vault, almShares);

        vm.startPrank(vault);
        IERC20(address(alm)).approve(address(cdp), almShares);
        cdp.postCollateral(almShares);
        vm.stopPrank();

        assertEq(cdp.collateralOf(vault), almShares);
        assertGt(cdp.collateralValueOf(vault), 0, "Should have USD value");

        emit log_named_decimal_uint("Collateral value USD", cdp.collateralValueOf(vault), 18);

        // Withdraw (no debt, so any CR is fine)
        vm.prank(vault);
        cdp.withdrawCollateral(almShares);
        assertEq(cdp.collateralOf(vault), 0);
    }

    function test_collateralRatio() public {
        // Supply
        _getUSDC(supplier, 10_000e6);
        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        vm.stopPrank();

        // Give vault ALM shares and post as collateral
        uint256 almShares = alm.balanceOf(address(this));
        alm.transfer(vault, almShares);
        vm.startPrank(vault);
        IERC20(address(alm)).approve(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Borrow
        cdp.borrow(1000e6);
        vm.stopPrank();

        uint256 cr = cdp.getCollateralRatio(vault);
        assertGt(cr, 1e18, "CR should be > 100%");

        emit log_named_decimal_uint("Collateral ratio", cr, 18);
    }

    function test_unauthorizedBorrower_reverts() public {
        vm.prank(address(0xdead));
        vm.expectRevert(AzothErrors.NotAuthorized.selector);
        cdp.borrow(1000e6);
    }

    function test_withdrawSupply() public {
        _getUSDC(supplier, 10_000e6);
        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 10_000e6);
        cdp.supply(10_000e6);
        cdp.withdrawSupply(5_000e6);
        vm.stopPrank();

        assertEq(cdp.suppliedAmount(supplier), 5_000e6);
        assertEq(cdp.totalSupplied(), 5_000e6);
    }
}
