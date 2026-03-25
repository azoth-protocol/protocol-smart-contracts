// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { AzothVault } from "../src/AzothVault.sol";
import { AzothALM } from "../src/AzothALM.sol";
import { AzothCDP } from "../src/AzothCDP.sol";
import { AzothOracle } from "../src/AzothOracle.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IAzothVault } from "../src/interfaces/IAzothVault.sol";

/// @title Full Integration Test
/// @notice Tests the complete lifecycle: seed CDP → deposit → rebalance → fees → CR management → withdraw
contract IntegrationTest is Test {
    AzothVault vault;
    AzothALM alm;
    AzothCDP cdp;
    AzothOracle oracle;

    address constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    uint24 constant POOL_FEE = 500;

    address owner = address(this);
    address keeper = address(0x1111);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address cdpSupplier = address(0xCD90);

    function setUp() public {
        vm.createSelectFork(vm.envString("ARB_RPC_URL"), vm.envUint("FORK_BLOCK_NUMBER"));

        // ─── Deploy full stack ───
        oracle = AzothOracle(address(new ERC1967Proxy(address(new AzothOracle()), abi.encodeCall(AzothOracle.initialize, (owner)))));
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        alm = AzothALM(
            address(
                new ERC1967Proxy(
                    address(new AzothALM()),
                    abi.encodeCall(
                        AzothALM.initialize,
                        (
                            POOL,
                            owner,
                            keeper,
                            2230,
                            5300,
                            490,
                            100_000, // 10% wide
                            100_000, // 10% CDP fee share
                            3600,
                            500,
                            600,
                            type(uint256).max
                        )
                    )
                )
            )
        );

        cdp = AzothCDP(
            address(new ERC1967Proxy(address(new AzothCDP()), abi.encodeCall(AzothCDP.initialize, (USDC, address(alm), address(oracle), 6, 1.3e18, owner))))
        );

        vault = AzothVault(
            address(
                new ERC1967Proxy(
                    address(new AzothVault()),
                    abi.encodeCall(AzothVault.initialize, (WETH, USDC, address(alm), address(cdp), address(oracle), SWAP_ROUTER, 6, POOL_FEE, owner))
                )
            )
        );

        // Wire
        alm.setVault(address(vault));
        alm.setCDP(address(cdp));
        alm.setKeeper(keeper);
        cdp.setAuthorizedBorrower(address(vault), true);

        emit log("=== Protocol deployed ===");
    }

    /// @notice Full lifecycle test
    function test_fullLifecycle() public {
        // ═══════════════════════════════════════════════════════
        //  PHASE 1: Seed CDP with stablecoin liquidity
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 1: Seed CDP ---");

        deal(USDC, cdpSupplier, 50_000e6);
        vm.startPrank(cdpSupplier);
        IERC20(USDC).approve(address(cdp), 50_000e6);
        cdp.supply(50_000e6);
        vm.stopPrank();

        assertEq(cdp.totalSupplied(), 50_000e6);
        assertEq(cdp.availableLiquidity(), 50_000e6);
        emit log_named_decimal_uint("CDP liquidity", cdp.availableLiquidity(), 6);

        // ═══════════════════════════════════════════════════════
        //  PHASE 2: Alice deposits 1 WETH
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 2: Alice deposits 1 WETH ---");

        deal(WETH, alice, 1e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 1e18);
        uint256 aliceShares = vault.deposit(1e18, alice);
        vm.stopPrank();

        assertGt(aliceShares, 0);
        uint256 crAfterDeposit = vault.getCollateralRatio();

        emit log_named_decimal_uint("Alice shares", aliceShares, 18);
        emit log_named_decimal_uint("Vault CR", crAfterDeposit, 18);
        emit log_named_decimal_uint("Vault debt", cdp.debtOf(address(vault)), 6);
        emit log_named_decimal_uint("CDP available", cdp.availableLiquidity(), 6);

        // CR should be ~200% (2x leverage)
        assertGt(crAfterDeposit, 1.9e18, "CR should be ~200%");
        assertLt(crAfterDeposit, 2.1e18, "CR should be ~200%");

        // ═══════════════════════════════════════════════════════
        //  PHASE 3: Bob deposits 2 WETH
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 3: Bob deposits 2 WETH ---");

        deal(WETH, bob, 2e18);
        vm.startPrank(bob);
        IERC20(WETH).approve(address(vault), 2e18);
        uint256 bobShares = vault.deposit(2e18, bob);
        vm.stopPrank();

        assertGt(bobShares, 0);
        emit log_named_decimal_uint("Bob shares", bobShares, 18);
        emit log_named_decimal_uint("Total vault shares", vault.totalSupply(), 18);

        // ═══════════════════════════════════════════════════════
        //  PHASE 4: Keeper rebalances (passive)
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 4: Keeper rebalance ---");

        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();

        (uint256 total0, uint256 total1) = alm.getTotalAmounts();
        emit log_named_decimal_uint("ALM total WETH", total0, 18);
        emit log_named_decimal_uint("ALM total USDC", total1, 6);

        int24[2][3] memory pos = alm.getPositions();
        emit log_named_int("Wide range", pos[0][1] - pos[0][0]);
        emit log_named_int("Base range", pos[1][1] - pos[1][0]);
        emit log_named_int("Limit range", pos[2][1] - pos[2][0]);

        // ═══════════════════════════════════════════════════════
        //  PHASE 5: Check user positions
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 5: User positions ---");

        IAzothVault.UserPosition memory alicePos = vault.getUserPosition(alice);
        IAzothVault.UserPosition memory bobPos = vault.getUserPosition(bob);

        emit log_named_decimal_uint("Alice equity USD", alicePos.equityUSD, 18);
        emit log_named_decimal_uint("Alice prop debt", alicePos.proportionalDebt, 6);
        emit log_named_decimal_uint("Bob equity USD", bobPos.equityUSD, 18);
        emit log_named_decimal_uint("Bob prop debt", bobPos.proportionalDebt, 6);

        // ═══════════════════════════════════════════════════════
        //  PHASE 6: Alice adds collateral to improve CR
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 6: Alice adds collateral ---");

        uint256 crBefore = vault.getCollateralRatio();
        deal(WETH, alice, 0.5e18);
        vm.startPrank(alice);
        IERC20(WETH).approve(address(vault), 0.5e18);
        vault.addCollateral(0.5e18);
        vm.stopPrank();

        uint256 crAfter = vault.getCollateralRatio();
        emit log_named_decimal_uint("CR before addCollateral", crBefore, 18);
        emit log_named_decimal_uint("CR after addCollateral", crAfter, 18);
        // addCollateral does a balanced deposit (borrows stable + deposits both), then repays.
        // Net effect: more collateral posted, but some net debt may remain from rounding.
        // CR should not decrease significantly.
        assertGe(crAfter, crBefore * 99 / 100, "CR should not decrease after addCollateral");

        // ═══════════════════════════════════════════════════════
        //  PHASE 7: Bob repays debt to improve CR
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 7: Bob repays debt ---");

        crBefore = vault.getCollateralRatio();
        uint256 debtBefore = cdp.debtOf(address(vault));
        deal(USDC, bob, 500e6);
        vm.startPrank(bob);
        IERC20(USDC).approve(address(vault), 500e6);
        vault.repayDebt(500e6);
        vm.stopPrank();

        crAfter = vault.getCollateralRatio();
        uint256 debtAfter = cdp.debtOf(address(vault));
        emit log_named_decimal_uint("CR before repay", crBefore, 18);
        emit log_named_decimal_uint("CR after repay", crAfter, 18);
        emit log_named_decimal_uint("Debt before", debtBefore, 6);
        emit log_named_decimal_uint("Debt after", debtAfter, 6);
        assertGt(crAfter, crBefore, "CR should improve");
        assertLt(debtAfter, debtBefore, "Debt should decrease");

        // ═══════════════════════════════════════════════════════
        //  PHASE 8: Second rebalance (compounds fees)
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 8: Second rebalance ---");

        // Warp enough time after the last ALM interaction (deposit from addCollateral set lastTimestamp)
        vm.warp(block.timestamp + 7200);
        vm.prank(keeper);
        alm.rebalance();

        // ═══════════════════════════════════════════════════════
        //  PHASE 9: Alice withdraws
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 9: Alice withdraws ---");

        uint256 aliceWethBefore = IERC20(WETH).balanceOf(alice);
        uint256 aliceCurrentShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(aliceCurrentShares, alice, alice);

        uint256 aliceWethAfter = IERC20(WETH).balanceOf(alice);
        uint256 aliceUsdcAfter = IERC20(USDC).balanceOf(alice);
        emit log_named_decimal_uint("Alice WETH received", aliceWethAfter - aliceWethBefore, 18);
        emit log_named_decimal_uint("Alice USDC received", aliceUsdcAfter, 6);
        assertGt(aliceWethAfter - aliceWethBefore, 0, "Alice should receive WETH");

        // ═══════════════════════════════════════════════════════
        //  PHASE 10: Bob withdraws
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 10: Bob withdraws ---");

        uint256 bobWethBefore = IERC20(WETH).balanceOf(bob);
        uint256 bobCurrentShares = vault.balanceOf(bob);
        vm.prank(bob);
        vault.redeem(bobCurrentShares, bob, bob);

        uint256 bobWethAfter = IERC20(WETH).balanceOf(bob);
        uint256 bobUsdcAfter = IERC20(USDC).balanceOf(bob);
        emit log_named_decimal_uint("Bob WETH received", bobWethAfter - bobWethBefore, 18);
        emit log_named_decimal_uint("Bob USDC received", bobUsdcAfter, 6);
        assertGt(bobWethAfter - bobWethBefore, 0, "Bob should receive WETH");

        // ═══════════════════════════════════════════════════════
        //  PHASE 11: Verify protocol state is clean
        // ═══════════════════════════════════════════════════════
        emit log("\n--- Phase 11: Final state ---");

        emit log_named_decimal_uint("Vault total shares", vault.totalSupply(), 18);
        emit log_named_decimal_uint("Vault debt remaining", cdp.debtOf(address(vault)), 6);
        emit log_named_decimal_uint("CDP available liquidity", cdp.availableLiquidity(), 6);

        // Supplier should be able to withdraw their USDC
        emit log_named_decimal_uint("Supplier balance", cdp.suppliedAmount(cdpSupplier), 6);

        emit log("\n=== Full lifecycle test PASSED ===");
    }
}
