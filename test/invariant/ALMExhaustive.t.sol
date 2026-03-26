// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";

/// @title ALM Exhaustive Tests
/// @notice Tests share price integrity, multi-rebalance stability, position accuracy, edge cases.
contract ALMExhaustiveTest is BaseTest {
    function setUp() public override {
        super.setUp();
        // Also allow this contract to deposit directly into ALM for isolated tests
        alm.setVault(address(this));
    }

    // ═══════════════════════════════════════════════════════════
    //                  SHARE PRICE INTEGRITY
    // ═══════════════════════════════════════════════════════════

    function test_sharePriceNeverDecreases_afterRebalance() public {
        deal(WETH, address(this), 5e18);
        deal(USDC, address(this), 10_000e6);
        IERC20(WETH).approve(address(alm), 5e18);
        IERC20(USDC).approve(address(alm), 10_000e6);
        alm.deposit(5e18, 10_000e6, 0, 0, address(this));

        uint256 priceBefore = _almSharePriceUSD();

        // Multiple rebalances without any trading
        for (uint256 i; i < 5; i++) {
            _rebalance();
        }

        uint256 priceAfter = _almSharePriceUSD();

        // Share price should not decrease from rebalancing alone
        // (may have tiny rounding differences)
        assertGe(priceAfter, priceBefore * 9999 / 10000, "Share price should not decrease significantly");
    }

    function test_sharePriceGrows_withFees() public {
        deal(WETH, address(this), 5e18);
        deal(USDC, address(this), 10_000e6);
        IERC20(WETH).approve(address(alm), 5e18);
        IERC20(USDC).approve(address(alm), 10_000e6);
        alm.deposit(5e18, 10_000e6, 0, 0, address(this));

        _rebalance();
        uint256 priceBefore = _almSharePriceUSD();

        // Generate fees and rebalance
        _generateFees(100e18);
        _rebalance();

        uint256 priceAfter = _almSharePriceUSD();
        assertGt(priceAfter, priceBefore, "Share price should grow from fees");
        emit log_named_decimal_uint("Price before", priceBefore, 18);
        emit log_named_decimal_uint("Price after", priceAfter, 18);
    }

    function test_noShareDilution_multipleDepositors() public {
        // First depositor
        deal(WETH, address(this), 2e18);
        deal(USDC, address(this), 4000e6);
        IERC20(WETH).approve(address(alm), 2e18);
        IERC20(USDC).approve(address(alm), 4000e6);
        (uint256 shares1,,) = alm.deposit(2e18, 4000e6, 0, 0, address(this));

        _rebalance();
        uint256 priceBefore = _almSharePriceUSD();

        // Generate fees
        _generateFees(50e18);
        _rebalance();

        uint256 priceBeforeDeposit2 = _almSharePriceUSD();

        // Second depositor comes in AFTER fees were generated
        // Route through vault (this contract) since ALM is now onlyVault
        deal(WETH, address(this), 2e18);
        deal(USDC, address(this), 4000e6);
        IERC20(WETH).approve(address(alm), 2e18);
        IERC20(USDC).approve(address(alm), 4000e6);
        (uint256 shares2,,) = alm.deposit(2e18, 4000e6, 0, 0, alice);

        uint256 priceAfterDeposit2 = _almSharePriceUSD();

        emit log_named_decimal_uint("Price before deposit2", priceBeforeDeposit2, 18);
        emit log_named_decimal_uint("Price after deposit2", priceAfterDeposit2, 18);
        emit log_named_decimal_uint("Shares1", shares1, 18);
        emit log_named_decimal_uint("Shares2", shares2, 18);

        // Share price should stay roughly the same after deposit2 (no dilution)
        uint256 diff = priceBeforeDeposit2 > priceAfterDeposit2 ? priceBeforeDeposit2 - priceAfterDeposit2 : priceAfterDeposit2 - priceBeforeDeposit2;
        assertLt(diff, priceBeforeDeposit2 / 100, "Share price should not change >1% from new deposit");

        // Depositor2 should get fewer shares for same amount (higher price)
        assertLt(shares2, shares1, "Later depositor should get fewer shares (higher price)");
    }

    // ═══════════════════════════════════════════════════════════
    //                  POSITION ACCURACY
    // ═══════════════════════════════════════════════════════════

    function test_positionsAreValid_afterRebalance() public {
        deal(WETH, address(this), 5e18);
        deal(USDC, address(this), 10_000e6);
        IERC20(WETH).approve(address(alm), 5e18);
        IERC20(USDC).approve(address(alm), 10_000e6);
        alm.deposit(5e18, 10_000e6, 0, 0, address(this));

        _rebalance();

        int24[2][3] memory pos = alm.getPositions();

        // All positions should have lower < upper
        for (uint256 i; i < 3; i++) {
            assertLt(pos[i][0], pos[i][1], "tickLower should be < tickUpper");
        }

        // Wide should be wider than base
        int24 wideRange = pos[0][1] - pos[0][0];
        int24 baseRange = pos[1][1] - pos[1][0];
        int24 limitRange = pos[2][1] - pos[2][0];

        assertGt(wideRange, baseRange, "Wide should be wider than base");
        assertGt(baseRange, limitRange, "Base should be wider than limit");

        // Check tick spacing alignment (all ticks should be multiples of 10)
        int24 tickSpacing = IUniswapV3Pool(POOL).tickSpacing();
        for (uint256 i; i < 3; i++) {
            assertEq(pos[i][0] % tickSpacing, 0, "Lower tick not aligned");
            assertEq(pos[i][1] % tickSpacing, 0, "Upper tick not aligned");
        }

        emit log_named_int("Wide range (ticks)", wideRange);
        emit log_named_int("Base range (ticks)", baseRange);
        emit log_named_int("Limit range (ticks)", limitRange);
    }

    function test_positionsReCenter_afterPriceMove() public {
        deal(WETH, address(this), 5e18);
        deal(USDC, address(this), 10_000e6);
        IERC20(WETH).approve(address(alm), 5e18);
        IERC20(USDC).approve(address(alm), 10_000e6);
        alm.deposit(5e18, 10_000e6, 0, 0, address(this));
        _rebalance();

        int24[2][3] memory posBefore = alm.getPositions();

        // Move the price by doing a large one-directional swap
        deal(WETH, address(this), 100e18);
        IERC20(WETH).approve(address(swapHelper), 100e18);
        swapHelper.swap0For1(100e18);

        _rebalance();

        int24[2][3] memory posAfter = alm.getPositions();

        // Positions should have shifted — base center should be different
        int24 baseCenterBefore = (posBefore[1][0] + posBefore[1][1]) / 2;
        int24 baseCenterAfter = (posAfter[1][0] + posAfter[1][1]) / 2;

        emit log_named_int("Base center before", baseCenterBefore);
        emit log_named_int("Base center after", baseCenterAfter);

        // After selling 100 WETH, price should drop, so center should move lower
        assertLt(baseCenterAfter, baseCenterBefore, "Positions should re-center to new price");
    }

    // ═══════════════════════════════════════════════════════════
    //                  WITHDRAWAL FAIRNESS
    // ═══════════════════════════════════════════════════════════

    function test_withdrawal_proportional() public {
        // Two depositors with 1:2 ratio
        deal(WETH, address(this), 1e18);
        deal(USDC, address(this), 2000e6);
        IERC20(WETH).approve(address(alm), 1e18);
        IERC20(USDC).approve(address(alm), 2000e6);
        (uint256 shares1,,) = alm.deposit(1e18, 2000e6, 0, 0, address(this));

        // Route through vault (this contract) since ALM is now onlyVault
        deal(WETH, address(this), 2e18);
        deal(USDC, address(this), 4000e6);
        IERC20(WETH).approve(address(alm), 2e18);
        IERC20(USDC).approve(address(alm), 4000e6);
        (uint256 shares2,,) = alm.deposit(2e18, 4000e6, 0, 0, alice);

        _rebalance();
        _generateFees(50e18);
        _rebalance();

        // Withdraw depositor1
        (uint256 out0_1, uint256 out1_1) = alm.withdraw(shares1, 0, 0, address(this));

        // Withdraw depositor2 — transfer shares to vault first since ALM is onlyVault
        vm.prank(alice);
        alm.transfer(address(this), shares2);
        (uint256 out0_2, uint256 out1_2) = alm.withdraw(shares2, 0, 0, alice);

        uint256 value1 = oracle.getValueUSD(WETH, out0_1) + oracle.getValueUSD(USDC, out1_1);
        uint256 value2 = oracle.getValueUSD(WETH, out0_2) + oracle.getValueUSD(USDC, out1_2);

        emit log_named_decimal_uint("Depositor1 withdraw value USD", value1, 18);
        emit log_named_decimal_uint("Depositor2 withdraw value USD", value2, 18);

        // Depositor2 should get roughly 2x what depositor1 gets
        uint256 ratio = (value2 * 100) / value1;
        assertGt(ratio, 190, "Ratio should be roughly 2x (>1.9x)");
        assertLt(ratio, 210, "Ratio should be roughly 2x (<2.1x)");
    }

    // ═══════════════════════════════════════════════════════════
    //                  EDGE CASES
    // ═══════════════════════════════════════════════════════════

    function test_depositAfterFullWithdrawal() public {
        // First deposit
        deal(WETH, address(this), 1e18);
        deal(USDC, address(this), 2000e6);
        IERC20(WETH).approve(address(alm), 1e18);
        IERC20(USDC).approve(address(alm), 2000e6);
        (uint256 shares,,) = alm.deposit(1e18, 2000e6, 0, 0, address(this));

        // Full withdrawal
        alm.withdraw(shares, 0, 0, address(this));

        // ALM should have only dead shares
        assertLe(alm.totalSupply(), 1000);

        // Second deposit should still work — route through vault (this contract)
        deal(WETH, address(this), 1e18);
        deal(USDC, address(this), 2000e6);
        IERC20(WETH).approve(address(alm), 1e18);
        IERC20(USDC).approve(address(alm), 2000e6);
        (uint256 shares2,,) = alm.deposit(1e18, 2000e6, 0, 0, alice);

        assertGt(shares2, 0, "Should be able to deposit after full withdrawal");
    }

    function test_zeroAmountDeposit_reverts() public {
        vm.expectRevert(AzothErrors.ZeroDeposit.selector);
        alm.deposit(0, 0, 0, 0, address(this));
    }

    function test_zeroSharesWithdraw_reverts() public {
        vm.expectRevert(AzothErrors.ZeroShares.selector);
        alm.withdraw(0, 0, 0, address(this));
    }

    function test_withdrawMoreThanBalance_reverts() public {
        deal(WETH, address(this), 1e18);
        deal(USDC, address(this), 2000e6);
        IERC20(WETH).approve(address(alm), 1e18);
        IERC20(USDC).approve(address(alm), 2000e6);
        alm.deposit(1e18, 2000e6, 0, 0, address(this));

        vm.expectRevert(); // ERC20 burn will fail
        alm.withdraw(type(uint256).max, 0, 0, address(this));
    }
}
