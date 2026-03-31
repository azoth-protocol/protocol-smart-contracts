// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { Quintessence } from "../../src/router/Quintessence.sol";
import { AzothLens } from "../../src/lens/AzothLens.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IAthanor } from "../../src/interfaces/IAthanor.sol";
import { ITransmuter } from "../../src/interfaces/ITransmuter.sol";
import { BaseTest } from "../helpers/BaseTest.sol";

contract AzothLensTest is BaseTest {
    AzothLens lens;
    Quintessence router;
    uint256 poolId;

    function setUp() public override {
        super.setUp();

        router = Quintessence(address(new ERC1967Proxy(address(new Quintessence()), abi.encodeCall(Quintessence.initialize, (owner)))));
        poolId = router.registerPool(address(vault));

        lens = new AzothLens(address(router));
    }

    // ═══════════════════════════════════════════════════════════
    //                    POOL COUNT
    // ═══════════════════════════════════════════════════════════

    function test_getPoolCount() public view {
        assertEq(lens.getPoolCount(), 1);
    }

    // ═══════════════════════════════════════════════════════════
    //                  POOL OVERVIEW (empty)
    // ═══════════════════════════════════════════════════════════

    function test_getPoolOverview_emptyPool() public view {
        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);

        assertEq(o.poolId, 0);
        assertTrue(o.active);
        assertEq(o.vault, address(vault));
        assertEq(o.volatileAsset, WETH);
        assertEq(o.stableAsset, USDC);
        assertEq(keccak256(bytes(o.volatileSymbol)), keccak256("WETH"));
        assertEq(keccak256(bytes(o.stableSymbol)), keccak256("USDC"));
        assertEq(o.volatileDecimals, 18);
        assertEq(o.stableDecimals, 6);
        assertEq(o.totalAssets, 0);
        assertEq(o.totalShares, 0);
        assertEq(o.almAddress, address(alm));
        assertEq(o.cdpAddress, address(cdp));
        assertEq(o.totalSupplied, 500_000e6); // seeded in BaseTest
        assertEq(o.totalBorrowed, 0);
        assertTrue(o.availableLiquidity > 0);
        assertEq(o.liquidationCR, 1.3e18);
        assertEq(o.liquidationBonus, 500);
    }

    // ═══════════════════════════════════════════════════════════
    //              POOL OVERVIEW (with deposits)
    // ═══════════════════════════════════════════════════════════

    function test_getPoolOverview_afterDeposit() public {
        _depositAsUser(alice, 1e18);

        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);

        assertTrue(o.totalAssets > 0);
        assertTrue(o.totalShares > 0);
        assertTrue(o.totalEquityUSD > 0);
        assertTrue(o.collateralRatio > 1e18); // healthy CR
        assertTrue(o.almTotalSupply > 0);
        assertTrue(o.almTotal0 > 0 || o.almTotal1 > 0);
        assertTrue(o.totalBorrowed > 0);
    }

    // ═══════════════════════════════════════════════════════════
    //                    GET ALL POOLS
    // ═══════════════════════════════════════════════════════════

    function test_getAllPools() public view {
        AzothLens.PoolOverview[] memory pools = lens.getAllPools();
        assertEq(pools.length, 1);
        assertEq(pools[0].vault, address(vault));
    }

    function test_getAllPools_multiplePools() public {
        // Register same vault again as second pool (fine for testing)
        router.registerPool(address(vault));

        AzothLens.PoolOverview[] memory pools = lens.getAllPools();
        assertEq(pools.length, 2);
    }

    // ═══════════════════════════════════════════════════════════
    //                   STRATEGY CONFIG
    // ═══════════════════════════════════════════════════════════

    function test_getStrategyConfig() public view {
        AzothLens.StrategyConfig memory s = lens.getStrategyConfig(poolId);

        // Values from BaseTest setUp: baseLower/Upper=2230, wideLower/Upper=5300, limitLower/Upper=490
        assertEq(s.baseLowerThreshold, 2230);
        assertEq(s.baseUpperThreshold, 2230);
        assertEq(s.wideLowerThreshold, 5300);
        assertEq(s.wideUpperThreshold, 5300);
        assertEq(s.limitLowerThreshold, 490);
        assertEq(s.limitUpperThreshold, 490);
        assertEq(s.wideRangeWeight, 100_000); // 10%
        assertEq(s.cdpFeeShare, 100_000); // 10%
        assertEq(s.rebalancePeriod, 3600);
        assertEq(s.maxTwapDeviation, 500);
        assertEq(s.twapDuration, 600);
        assertEq(s.maxTotalSupply, type(uint256).max);
    }

    // ═══════════════════════════════════════════════════════════
    //                   FULL POOL DATA
    // ═══════════════════════════════════════════════════════════

    function test_getFullPoolData() public {
        _depositAsUser(alice, 1e18);

        AzothLens.FullPoolData memory data = lens.getFullPoolData(poolId);

        assertTrue(data.volatilePrice > 0);
        assertTrue(data.stablePrice > 0);
        assertEq(data.overview.poolId, 0);
        assertEq(data.strategy.baseLowerThreshold, 2230);
    }

    // ═══════════════════════════════════════════════════════════
    //                   USER POSITIONS
    // ═══════════════════════════════════════════════════════════

    function test_getUserPosition_noPosition() public view {
        AzothLens.UserPoolPosition memory pos = lens.getUserPosition(poolId, bob);
        assertEq(pos.shares, 0);
        assertEq(pos.equityUSD, 0);
        assertEq(pos.redeemableAssets, 0);
    }

    function test_getUserPosition_withDeposit() public {
        uint256 shares = _depositAsUser(alice, 2e18);

        AzothLens.UserPoolPosition memory pos = lens.getUserPosition(poolId, alice);

        assertEq(pos.shares, shares);
        assertTrue(pos.equityUSD > 0);
        assertTrue(pos.proportionalDebt > 0);
        assertTrue(pos.proportionalCollateral > 0);
        assertTrue(pos.redeemableAssets > 0);
        assertEq(pos.poolId, 0);
        assertEq(pos.vault, address(vault));
        assertEq(keccak256(bytes(pos.volatileSymbol)), keccak256("WETH"));
    }

    function test_getUserPositions_batch() public {
        _depositAsUser(alice, 1e18);

        uint256[] memory ids = new uint256[](1);
        ids[0] = poolId;

        AzothLens.UserPoolPosition[] memory positions = lens.getUserPositions(ids, alice);
        assertEq(positions.length, 1);
        assertTrue(positions[0].shares > 0);
    }

    // ═══════════════════════════════════════════════════════════
    //                  SUPPLIER POSITIONS
    // ═══════════════════════════════════════════════════════════

    function test_getSupplierPosition() public view {
        // `supplier` seeded 500k USDC in BaseTest
        AzothLens.SupplierPosition memory pos = lens.getSupplierPosition(poolId, supplier);

        assertEq(pos.supplied, 500_000e6);
        assertEq(pos.pendingStableFees, 0); // no fees yet
        assertEq(pos.cdp, address(cdp));
    }

    function test_getSupplierPosition_withFees() public {
        _depositAsUser(alice, 10e18);
        _generateFees(50e18);
        _rebalance();

        AzothLens.SupplierPosition memory pos = lens.getSupplierPosition(poolId, supplier);
        assertEq(pos.supplied, 500_000e6);
        assertTrue(pos.pendingStableFees > 0); // fees accrued after rebalance
    }

    function test_getSupplierPositions_batch() public view {
        uint256[] memory ids = new uint256[](1);
        ids[0] = poolId;

        AzothLens.SupplierPosition[] memory positions = lens.getSupplierPositions(ids, supplier);
        assertEq(positions.length, 1);
        assertEq(positions[0].supplied, 500_000e6);
    }

    // ═══════════════════════════════════════════════════════════
    //                   USER PORTFOLIO
    // ═══════════════════════════════════════════════════════════

    function test_getUserPortfolio_empty() public view {
        AzothLens.UserPortfolio memory portfolio = lens.getUserPortfolio(bob);
        assertEq(portfolio.vaultPositions.length, 0);
        assertEq(portfolio.supplyPositions.length, 0);
    }

    function test_getUserPortfolio_vaultOnly() public {
        _depositAsUser(alice, 1e18);

        AzothLens.UserPortfolio memory portfolio = lens.getUserPortfolio(alice);
        assertEq(portfolio.vaultPositions.length, 1);
        assertEq(portfolio.supplyPositions.length, 0);
        assertTrue(portfolio.vaultPositions[0].shares > 0);
    }

    function test_getUserPortfolio_supplyOnly() public view {
        AzothLens.UserPortfolio memory portfolio = lens.getUserPortfolio(supplier);
        assertEq(portfolio.vaultPositions.length, 0);
        assertEq(portfolio.supplyPositions.length, 1);
        assertEq(portfolio.supplyPositions[0].supplied, 500_000e6);
    }

    function test_getUserPortfolio_both() public {
        // Supplier also deposits into vault
        deal(WETH, supplier, 1e18);
        vm.startPrank(supplier);
        IERC20(WETH).approve(address(vault), 1e18);
        vault.deposit(1e18, supplier);
        vm.stopPrank();

        AzothLens.UserPortfolio memory portfolio = lens.getUserPortfolio(supplier);
        assertEq(portfolio.vaultPositions.length, 1);
        assertEq(portfolio.supplyPositions.length, 1);
    }

    // ═══════════════════════════════════════════════════════════
    //                      PRICES
    // ═══════════════════════════════════════════════════════════

    function test_getPoolPrices() public view {
        (uint256 volatilePrice, uint256 stablePrice) = lens.getPoolPrices(poolId);
        assertTrue(volatilePrice > 1000e18); // ETH > $1000
        assertTrue(stablePrice > 0.99e18 && stablePrice < 1.01e18); // USDC ≈ $1
    }

    // ═══════════════════════════════════════════════════════════
    //              POSITIONS TICK RANGES
    // ═══════════════════════════════════════════════════════════

    function test_poolOverview_hasPositionTicks() public {
        _depositAsUser(alice, 1e18);

        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);
        // Wide range should be wider than base
        int24 wideWidth = o.positions[0][1] - o.positions[0][0];
        int24 baseWidth = o.positions[1][1] - o.positions[1][0];
        assertTrue(wideWidth > baseWidth);
    }

    // ═══════════════════════════════════════════════════════════
    //              MULTI-USER SCENARIO
    // ═══════════════════════════════════════════════════════════

    function test_multiUser_positions() public {
        _depositAsUser(alice, 3e18);
        _depositAsUser(bob, 1e18);

        AzothLens.UserPoolPosition memory alicePos = lens.getUserPosition(poolId, alice);
        AzothLens.UserPoolPosition memory bobPos = lens.getUserPosition(poolId, bob);

        assertTrue(alicePos.shares > bobPos.shares);
        assertTrue(alicePos.equityUSD > bobPos.equityUSD);
        assertTrue(alicePos.proportionalDebt > bobPos.proportionalDebt);
    }

    // ═══════════════════════════════════════════════════════════
    //              FEE TRACKING (CLAIMED + UNCLAIMED)
    // ═══════════════════════════════════════════════════════════

    function test_fees_zeroBeforeActivity() public {
        _depositAsUser(alice, 1e18);

        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);
        assertEq(o.claimedFees0, 0);
        assertEq(o.claimedFees1, 0);
        // Unclaimed may be zero or very small (deposit itself doesn't generate fees)
    }

    function test_unclaimedFees_accumulateAfterSwaps() public {
        _depositAsUser(alice, 10e18);

        // Generate trading volume — fees accrue in the pool but are unclaimed
        _generateFees(50e18);

        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);

        // Claimed should still be zero (no rebalance has collected fees yet)
        assertEq(o.claimedFees0, 0);
        assertEq(o.claimedFees1, 0);

        // Unclaimed should be non-zero from swap fees
        assertTrue(o.unclaimedFees0 > 0 || o.unclaimedFees1 > 0, "unclaimed fees should be > 0 after swaps");
    }

    function test_claimedFees_increaseAfterRebalance() public {
        _depositAsUser(alice, 10e18);
        _generateFees(50e18);

        // Snapshot unclaimed before rebalance
        AzothLens.PoolOverview memory before = lens.getPoolOverview(poolId);
        uint256 unclaimedBefore0 = before.unclaimedFees0;
        uint256 unclaimedBefore1 = before.unclaimedFees1;
        assertTrue(unclaimedBefore0 > 0 || unclaimedBefore1 > 0, "precondition: unclaimed > 0");

        // Rebalance collects fees
        _rebalance();

        AzothLens.PoolOverview memory after_ = lens.getPoolOverview(poolId);

        // Claimed fees should now be non-zero
        assertTrue(after_.claimedFees0 > 0 || after_.claimedFees1 > 0, "claimed fees should be > 0 after rebalance");

        // Claimed should match what Transmuter reports directly
        assertEq(after_.claimedFees0, alm.totalFeesCollected0());
        assertEq(after_.claimedFees1, alm.totalFeesCollected1());
    }

    function test_fees_multipleRebalances_accumulate() public {
        _depositAsUser(alice, 10e18);

        // Round 1: generate fees + rebalance
        _generateFees(30e18);
        _rebalance();

        AzothLens.PoolOverview memory after1 = lens.getPoolOverview(poolId);
        uint256 claimed0_r1 = after1.claimedFees0;
        uint256 claimed1_r1 = after1.claimedFees1;

        // Round 2: generate more fees + rebalance again
        _generateFees(30e18);
        _rebalance();

        AzothLens.PoolOverview memory after2 = lens.getPoolOverview(poolId);

        // Cumulative claimed fees should only increase
        assertTrue(after2.claimedFees0 >= claimed0_r1, "claimed0 should be monotonically increasing");
        assertTrue(after2.claimedFees1 >= claimed1_r1, "claimed1 should be monotonically increasing");
        assertTrue(after2.claimedFees0 > claimed0_r1 || after2.claimedFees1 > claimed1_r1, "total claimed should increase after more volume + rebalance");
    }

    function test_sharePrices_increaseAfterEachTrade() public {
        _depositAsUser(alice, 10e18);
        _rebalance();

        AzothLens.FullPoolData memory dataBefore = lens.getFullPoolData(poolId);
        uint256 almPriceBefore = dataBefore.almSharePriceUSD;
        uint256 vaultPriceBefore = dataBefore.vaultSharePrice;
        assertGt(almPriceBefore, 0, "Initial ALM share price should be positive");
        assertGt(vaultPriceBefore, 0, "Initial vault share price should be positive");

        // 5 rounds of trading + rebalance, check prices increase each round
        uint256 prevAlmPrice = almPriceBefore;
        uint256 prevVaultPrice = vaultPriceBefore;

        for (uint256 i; i < 5; i++) {
            _generateFees(30e18);
            _rebalance();

            AzothLens.FullPoolData memory dataAfter = lens.getFullPoolData(poolId);

            assertGt(dataAfter.almSharePriceUSD, prevAlmPrice, "ALM share price must increase after each trade round");
            assertGe(dataAfter.vaultSharePrice, prevVaultPrice * 9999 / 10000, "Vault share price must not decrease after fee round");

            prevAlmPrice = dataAfter.almSharePriceUSD;
            prevVaultPrice = dataAfter.vaultSharePrice;
        }

        // Overall growth should be significant
        uint256 almGrowthPpm = ((prevAlmPrice - almPriceBefore) * 1_000_000) / almPriceBefore;
        assertGt(almGrowthPpm, 0, "ALM share price must show measurable growth over 5 rounds");
    }

    function test_fees_consistentWithTransmuterState() public {
        _depositAsUser(alice, 10e18);
        _generateFees(50e18);
        _rebalance();
        _generateFees(20e18);

        AzothLens.PoolOverview memory o = lens.getPoolOverview(poolId);

        // Claimed must exactly match Transmuter storage
        assertEq(o.claimedFees0, alm.totalFeesCollected0());
        assertEq(o.claimedFees1, alm.totalFeesCollected1());

        // Total fees (claimed + unclaimed) should be > claimed alone since
        // we generated more volume after the rebalance
        uint256 totalFees0 = o.claimedFees0 + o.unclaimedFees0;
        uint256 totalFees1 = o.claimedFees1 + o.unclaimedFees1;
        assertTrue(totalFees0 > o.claimedFees0 || totalFees1 > o.claimedFees1, "unclaimed should add to total after more swaps");
    }
}
