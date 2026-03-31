// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "../helpers/BaseTest.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title ALM Exhaustive Tests
/// @notice Share price integrity, multi-rebalance stability, position accuracy, withdrawal fairness, edge cases.
contract ALMExhaustiveTest is BaseTest {
    function setUp() public override {
        super.setUp();
        alm.setVault(address(this));
    }

    function _depositDirect(uint256 wethAmt, uint256 usdcAmt, address to) internal returns (uint256 shares) {
        deal(WETH, address(this), wethAmt);
        deal(USDC, address(this), usdcAmt);
        IERC20(WETH).approve(address(alm), wethAmt);
        IERC20(USDC).approve(address(alm), usdcAmt);
        (shares,,) = alm.deposit(wethAmt, usdcAmt, 0, 0, to);
    }

    // ═══════════════════════════════════════════════════════════
    //                  SHARE PRICE INTEGRITY
    // ═══════════════════════════════════════════════════════════

    function test_sharePriceNeverDecreases_afterRebalance() public {
        _depositDirect(5e18, 10_000e6, address(this));

        uint256 priceBefore = _almSharePriceUSD();
        assertGt(priceBefore, 0, "Initial price must be positive");

        for (uint256 i; i < 5; i++) {
            _rebalance();
        }

        uint256 priceAfter = _almSharePriceUSD();
        assertGe(priceAfter, priceBefore * 9999 / 10000, "Share price should not decrease >0.01% from rebalancing alone");
    }

    function test_sharePriceGrows_withFees() public {
        _depositDirect(5e18, 10_000e6, address(this));
        _rebalance();

        uint256 priceBefore = _almSharePriceUSD();

        _generateFees(100e18);
        _rebalance();

        uint256 priceAfter = _almSharePriceUSD();
        assertGt(priceAfter, priceBefore, "Share price must grow from fees");

        uint256 growthPpm = ((priceAfter - priceBefore) * 1_000_000) / priceBefore;
        assertGt(growthPpm, 0, "Growth should be measurable");
    }

    function test_noShareDilution_multipleDepositors() public {
        uint256 shares1 = _depositDirect(2e18, 4000e6, address(this));
        _rebalance();

        _generateFees(50e18);
        _rebalance();

        uint256 priceBeforeDeposit2 = _almSharePriceUSD();

        uint256 shares2 = _depositDirect(2e18, 4000e6, alice);

        uint256 priceAfterDeposit2 = _almSharePriceUSD();

        // Share price should not change >1% from new deposit
        uint256 priceDiff = priceBeforeDeposit2 > priceAfterDeposit2 ? priceBeforeDeposit2 - priceAfterDeposit2 : priceAfterDeposit2 - priceBeforeDeposit2;
        assertLt(priceDiff, priceBeforeDeposit2 / 100, "Share price should not change >1% from new deposit");

        // Later depositor gets fewer shares (higher price)
        assertLt(shares2, shares1, "Later depositor should get fewer shares at higher price");
    }

    // ═══════════════════════════════════════════════════════════
    //                  POSITION ACCURACY
    // ═══════════════════════════════════════════════════════════

    function test_positionsAreValid_afterRebalance() public {
        _depositDirect(5e18, 10_000e6, address(this));
        _rebalance();

        int24[2][3] memory pos = alm.getPositions();
        int24 tickSpacing = IUniswapV3Pool(POOL).tickSpacing();

        for (uint256 i; i < 3; i++) {
            assertLt(pos[i][0], pos[i][1], "tickLower must be < tickUpper");
            assertEq(pos[i][0] % tickSpacing, 0, "Lower tick not aligned");
            assertEq(pos[i][1] % tickSpacing, 0, "Upper tick not aligned");
        }

        int24 wideRange = pos[0][1] - pos[0][0];
        int24 baseRange = pos[1][1] - pos[1][0];
        int24 limitRange = pos[2][1] - pos[2][0];
        assertGt(wideRange, baseRange, "Wide should be wider than base");
        assertGt(baseRange, limitRange, "Base should be wider than limit");
    }

    function test_positionsReCenter_afterPriceMove() public {
        _depositDirect(5e18, 10_000e6, address(this));
        _rebalance();

        int24[2][3] memory posBefore = alm.getPositions();

        // Large one-directional swap to move price
        deal(WETH, address(this), 100e18);
        IERC20(WETH).approve(address(swapHelper), 100e18);
        swapHelper.swap0For1(100e18);

        _rebalance();

        int24[2][3] memory posAfter = alm.getPositions();

        // Base center should shift after price move
        int24 baseCenterBefore = (posBefore[1][0] + posBefore[1][1]) / 2;
        int24 baseCenterAfter = (posAfter[1][0] + posAfter[1][1]) / 2;
        assertLt(baseCenterAfter, baseCenterBefore, "Positions should re-center lower after selling WETH");
    }

    // ═══════════════════════════════════════════════════════════
    //                  WITHDRAWAL FAIRNESS
    // ═══════════════════════════════════════════════════════════

    function test_withdrawal_proportional() public {
        uint256 shares1 = _depositDirect(1e18, 2000e6, address(this));
        uint256 shares2 = _depositDirect(2e18, 4000e6, alice);

        _rebalance();
        _generateFees(50e18);
        _rebalance();

        // Withdraw depositor1
        (uint256 out0_1, uint256 out1_1) = alm.withdraw(shares1, 0, 0, address(this));

        // Withdraw depositor2
        vm.prank(alice);
        alm.transfer(address(this), shares2);
        (uint256 out0_2, uint256 out1_2) = alm.withdraw(shares2, 0, 0, alice);

        uint256 value1 = oracle.getValueUSD(WETH, out0_1) + oracle.getValueUSD(USDC, out1_1);
        uint256 value2 = oracle.getValueUSD(WETH, out0_2) + oracle.getValueUSD(USDC, out1_2);

        // Depositor2 deposited 2x → should get ~2x withdrawal value
        uint256 ratio = (value2 * 100) / value1;
        assertGt(ratio, 190, "2x depositor should get >1.9x value");
        assertLt(ratio, 210, "2x depositor should get <2.1x value");
    }

    // ═══════════════════════════════════════════════════════════
    //                  EDGE CASES
    // ═══════════════════════════════════════════════════════════

    function test_depositAfterFullWithdrawal() public {
        uint256 shares = _depositDirect(1e18, 2000e6, address(this));
        alm.withdraw(shares, 0, 0, address(this));

        assertLe(alm.totalSupply(), 1000, "Should only have dead shares");

        uint256 shares2 = _depositDirect(1e18, 2000e6, alice);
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
        _depositDirect(1e18, 2000e6, address(this));

        vm.expectRevert();
        alm.withdraw(type(uint256).max, 0, 0, address(this));
    }
}
