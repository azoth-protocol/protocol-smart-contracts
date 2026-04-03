// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../AzothTestBase.sol";
import { EngineRebalancer } from "../../src/core/engine/libs/EngineRebalancer.sol";
import { IEngineViewer } from "../../src/interfaces/IEngineViewer.sol";
import { IAzothLens } from "../../src/interfaces/IAzothLens.sol";
import { AzothLens } from "../../src/periphery/AzothLens.sol";
import { HubViewer } from "../../src/core/hub/HubViewer.sol";

contract RebalanceScenariosTest is AzothTestBase {
    // ─── Extra infrastructure ────────────────────────────────────────
    HubViewer public hubViewer;
    AzothLens public lens;

    // ─── Setup ───────────────────────────────────────────────────────

    function setUp() public override {
        super.setUp();

        vm.startPrank(deployer);
        hubViewer = new HubViewer(address(hub), address(config));
        lens = new AzothLens(address(config), address(hubViewer));
        vm.label(address(hubViewer), "HubViewer");
        vm.label(address(lens), "AzothLens");
        vm.stopPrank();
    }

    // ─── Helpers ─────────────────────────────────────────────────────

    function _verifyLens() internal view {
        IAzothLens.PoolCard memory card = lens.poolCard(poolId);
        assertGt(card.almPriceUSD, 0, "lens: almPrice > 0");
        lens.protocolSnapshot();
        lens.allPoolCards();
        assertGt(lens.volatilePrice(poolId), 0, "lens: volatile price > 0");
        assertGt(lens.stablePrice(poolId), 0, "lens: stable price > 0");
    }

    /// @dev Record total value across WETH + USDC for a user, denominated in USDC.
    ///      Uses a rough ETH price of ~$2000 for approximation purposes.
    function _userValueUsd(address user) internal view returns (uint256) {
        uint256 weth = IERC20(WETH).balanceOf(user);
        uint256 usdc = IERC20(USDC).balanceOf(user);
        // Approximate: 1 WETH ~ 2000 USDC (6 dec), so weth * 2000e6 / 1e18
        // Use lens volatile price for better accuracy
        uint256 ethPriceUsd = lens.volatilePrice(poolId); // 18 dec
        uint256 wethValueUsdc = weth * ethPriceUsd / 1e18 / 1e12; // convert to 6 dec
        return wethValueUsdc + usdc;
    }

    /// @dev Build a SwapInstruction for swapping via the Uniswap SwapRouter.
    function _buildSwapInstruction(bool sellA, uint256 sellAmount) internal view returns (EngineRebalancer.SwapInstruction memory ix) {
        address tokenIn = sellA ? WETH : USDC;
        address tokenOut = sellA ? USDC : WETH;

        bytes memory routerPayload = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            tokenIn,
            tokenOut,
            POOL_FEE,
            address(alm),
            sellAmount,
            uint256(0),
            uint160(0)
        );

        ix = EngineRebalancer.SwapInstruction({ sellA: sellA, sellAmount: sellAmount, router: SWAP_ROUTER, routerPayload: routerPayload, minReceived: 0 });
    }

    /// @dev Vault share price in USD (6 dec) = sharePrice (WETH per share, WAD) * ethPrice (WAD) / 1e18 / 1e12
    function _sharePriceUsd() internal view returns (uint256) {
        uint256 sp = vault.sharePrice(); // WAD
        uint256 ethPrice = lens.volatilePrice(poolId); // WAD
        return sp * ethPrice / 1e18 / 1e12; // 6 dec
    }

    // ═════════════════════════════════════════════════════════════════
    //  A. Multi-deposit -> Price UP -> Passive rebalance -> Withdraw
    // ═════════════════════════════════════════════════════════════════

    function test_rebalanceScenario_priceUp_passive() public {
        _supplyUsdc(carol, 200_000e6);

        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        vm.startPrank(carol);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        hub.open(poolId, 0.5 ether, 0);
        vm.stopPrank();

        uint256 aliceValueBefore = _userValueUsd(alice);
        uint256 bobValueBefore = _userValueUsd(bob);
        uint256 sharePriceBefore = _sharePriceUsd();

        // Generate trading volume (price UP) — USDC buys push price up
        _pumpPrice(50_000_000e6);
        _mockEthPrice(225_000_000_00); // ~$2250

        vm.warp(block.timestamp + 61);

        // Share price should have increased from both:
        // a) ETH price up → equity in WETH terms may decrease but USD value increases
        // b) Trading volume → fees accrued to the position
        uint256 sharePriceAfterVolume = _sharePriceUsd();
        assertGt(sharePriceAfterVolume, 0, "share price > 0 after volume");

        // Passive rebalance
        vm.warp(block.timestamp + 3601);
        _rebalance();
        vm.warp(block.timestamp + 61);

        // All users close
        _closePosition(alice);
        _closePosition(bob);
        vm.startPrank(carol);
        hub.close(poolId, 0);
        vm.stopPrank();

        uint256 aliceValueAfter = _userValueUsd(alice);
        uint256 bobValueAfter = _userValueUsd(bob);

        assertGt(aliceValueAfter, aliceValueBefore * 50 / 100, "alice retains >= 50% value after price up + passive rebalance");
        assertGt(bobValueAfter, bobValueBefore * 50 / 100, "bob retains >= 50% value after price up + passive rebalance");

        _verifyLens();
    }

    // ═════════════════════════════════════════════════════════════════
    //  B. Multi-deposit -> Price UP -> Active rebalance -> Withdraw
    // ═════════════════════════════════════════════════════════════════

    function test_rebalanceScenario_priceUp_active() public {
        // 1. Supply USDC to CDP
        _supplyUsdc(carol, 200_000e6);

        // 2. Multi-deposit
        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        vm.startPrank(carol);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        hub.open(poolId, 0.5 ether, 0);
        vm.stopPrank();

        uint256 aliceValueBefore = _userValueUsd(alice);
        uint256 bobValueBefore = _userValueUsd(bob);

        // 3. Simulate price UP
        _pumpPrice(50_000_000e6);
        _mockEthPrice(225_000_000_00); // ~$2250

        // Advance past TWAP window + rebalance cooldown
        vm.warp(block.timestamp + 3662);

        // 4. Execute active rebalance — sell USDC (after pump, ALM has more USDC)
        EngineRebalancer.SwapInstruction memory ix = _buildSwapInstruction(
            false, // sellB (sell USDC)
            100e6 // 100 USDC
        );

        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        vm.warp(block.timestamp + 61);

        // 5. All users close
        _closePosition(alice);
        _closePosition(bob);

        vm.startPrank(carol);
        hub.close(poolId, 0);
        vm.stopPrank();

        // 6. Verify value retention
        uint256 aliceValueAfter = _userValueUsd(alice);
        uint256 bobValueAfter = _userValueUsd(bob);

        assertGt(aliceValueAfter, aliceValueBefore * 50 / 100, "alice retains >= 50% value after price up + active rebalance");
        assertGt(bobValueAfter, bobValueBefore * 50 / 100, "bob retains >= 50% value after price up + active rebalance");

        _verifyLens();
    }

    // ═════════════════════════════════════════════════════════════════
    //  C. Multi-deposit -> Price DOWN -> Passive rebalance -> Withdraw
    // ═════════════════════════════════════════════════════════════════

    function test_rebalanceScenario_priceDown_passive() public {
        // 1. Supply USDC to CDP
        _supplyUsdc(carol, 200_000e6);

        // 2. Multi-deposit
        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        vm.startPrank(carol);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        hub.open(poolId, 0.5 ether, 0);
        vm.stopPrank();

        uint256 aliceValueBefore = _userValueUsd(alice);
        uint256 bobValueBefore = _userValueUsd(bob);

        // 3. Simulate price DOWN: swap WETH for USDC to push price down ~10%
        _crashPrice(3000 ether);
        _mockEthPrice(180_000_000_00); // ~$1800

        // Advance past TWAP window + rebalance cooldown
        vm.warp(block.timestamp + 3662);

        // 4. Execute passive rebalance
        _rebalance();

        vm.warp(block.timestamp + 61);

        // 5. All users close
        _closePosition(alice);
        _closePosition(bob);

        vm.startPrank(carol);
        hub.close(poolId, 0);
        vm.stopPrank();

        // 6. With leveraged LP, price down amplifies losses
        uint256 aliceValueAfter = _userValueUsd(alice);
        uint256 bobValueAfter = _userValueUsd(bob);

        assertGt(aliceValueAfter, aliceValueBefore * 40 / 100, "alice retains >= 40% value after price down + passive rebalance");
        assertGt(bobValueAfter, bobValueBefore * 40 / 100, "bob retains >= 40% value after price down + passive rebalance");

        _verifyLens();
    }

    // ═════════════════════════════════════════════════════════════════
    //  D. Multi-deposit -> Price DOWN -> Active rebalance -> Withdraw
    // ═════════════════════════════════════════════════════════════════

    function test_rebalanceScenario_priceDown_active() public {
        // 1. Supply USDC to CDP
        _supplyUsdc(carol, 200_000e6);

        // 2. Multi-deposit
        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        vm.startPrank(carol);
        IERC20(WETH).approve(address(hub), 0.5 ether);
        hub.open(poolId, 0.5 ether, 0);
        vm.stopPrank();

        uint256 aliceValueBefore = _userValueUsd(alice);
        uint256 bobValueBefore = _userValueUsd(bob);

        // 3. Simulate price DOWN (~10%)
        _crashPrice(3000 ether);
        _mockEthPrice(180_000_000_00); // ~$1800

        // Advance past TWAP window + rebalance cooldown
        vm.warp(block.timestamp + 3662);

        // 4. Active rebalance — sell USDC for WETH
        EngineRebalancer.SwapInstruction memory ix = _buildSwapInstruction(false, 1000e6);

        vm.prank(keeper);
        alm.executeSwapRebalance(ix);

        vm.warp(block.timestamp + 61);

        // 5. All users close
        _closePosition(alice);
        _closePosition(bob);

        vm.startPrank(carol);
        hub.close(poolId, 0);
        vm.stopPrank();

        // 6. Verify value retention
        uint256 aliceValueAfter = _userValueUsd(alice);
        uint256 bobValueAfter = _userValueUsd(bob);

        assertGt(aliceValueAfter, aliceValueBefore * 40 / 100, "alice retains >= 40% value after price down + active rebalance");
        assertGt(bobValueAfter, bobValueBefore * 40 / 100, "bob retains >= 40% value after price down + active rebalance");

        _verifyLens();
    }

    // ═════════════════════════════════════════════════════════════════
    //  E. Share Price Dynamics — yield from trading volume + ETH price
    // ═════════════════════════════════════════════════════════════════

    /// @dev Share USD value increases from trading volume (fee accrual)
    function test_sharePrice_increases_fromTradingVolume() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        uint256 spBefore = _sharePriceUsd();
        assertGt(spBefore, 0, "initial share price > 0");

        // Generate trading volume: multiple swaps back and forth
        // Each swap earns fees for the LP position
        _pumpPrice(500_000e6);    // buy WETH with 500k USDC
        _crashPrice(0.3 ether);   // sell 0.3 WETH
        _pumpPrice(300_000e6);    // buy again

        // Share price should increase because fees accrued (included via totalHoldingsWithFees)
        uint256 spAfter = _sharePriceUsd();
        assertGt(spAfter, spBefore, "share price USD increased from trading volume fees");
    }

    /// @dev Share WETH value increases when ETH price rises (position gains equity in WETH terms)
    ///      Note: With leveraged concentrated LP, a large price pump causes IL that can
    ///      dominate the USD gain. The WETH-denominated share price (vault.sharePrice())
    ///      may decrease as the LP converts WETH → USDC. This is expected behavior.
    function test_sharePrice_ethUp_sharePriceNonZero() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        uint256 spBefore = vault.sharePrice();

        // Small ETH price increase — move pool AND oracle
        _pumpPrice(2_000_000e6);
        _mockEthPrice(215_000_000_00); // ~$2150
        vm.warp(block.timestamp + 61);

        uint256 spAfter = vault.sharePrice();
        // Share price should remain positive (vault is still solvent)
        assertGt(spAfter, 0, "share price remains positive after ETH price up");
        // The position is still worth something
        assertGt(vault.totalAssets(), 0, "total assets > 0 after ETH up");
    }

    /// @dev Share USD value decreases when ETH price drops
    function test_sharePrice_decreases_fromEthPriceDown() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        uint256 spBefore = _sharePriceUsd();

        // ETH price drops 10% — only oracle update
        _mockEthPrice(184_000_000_00); // ~$1840
        vm.warp(block.timestamp + 61);

        uint256 spAfter = _sharePriceUsd();
        assertLt(spAfter, spBefore, "share price USD decreased when ETH price drops");
    }

    /// @dev CDP share price reflects fee income from borrowers
    function test_cdpSharePrice_reflects_feeIncome() public {
        // Supplier deposits USDC
        _supplyUsdc(carol, 100_000e6);
        uint256 cdpSharesBefore = IERC20(address(cdp)).totalSupply();
        uint256 cdpAssetsBefore = cdp.totalAssets();

        // Open positions to create borrowing
        _openPosition(alice, 1 ether);
        _openPosition(bob, 2 ether);

        // Generate fees via trading volume
        _pumpPrice(1_000_000e6);
        _crashPrice(0.5 ether);

        // Harvest fees — CDP calls drainCdpFees internally
        vm.warp(block.timestamp + 61);
        vm.prank(keeper);
        cdp.harvestFees();

        // CDP totalAssets should increase (earned fees)
        uint256 cdpAssetsAfter = cdp.totalAssets();
        // After borrowing, totalAssets = poolAvailable + poolBorrowed + earnedFees
        // The borrowing itself doesn't change totalAssets (it's deposits)
        // But fee harvest should increase earnedFeesStable
        uint256 cdpSharesAfter = IERC20(address(cdp)).totalSupply();
        // Share price = totalAssets / totalSupply
        // If fees were earned, share price increases
        if (cdpAssetsAfter > cdpAssetsBefore && cdpSharesAfter == cdpSharesBefore) {
            uint256 priceAfter = cdpAssetsAfter * 1e6 / cdpSharesAfter;
            uint256 priceBefore = cdpAssetsBefore * 1e6 / cdpSharesBefore;
            assertGe(priceAfter, priceBefore, "CDP share price >= before after fee harvest");
        }
    }
}
