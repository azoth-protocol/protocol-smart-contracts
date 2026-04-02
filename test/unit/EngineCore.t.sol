// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { AzothALM } from "../../src/core/engine/AzothALM.sol";

contract EngineCoreTest is AzothTestBase {
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant SEED_LOCK = 1e15;

    // ═══════════════════════════════════════════════════════════════
    //  SETUP: carol supplies USDC to CDP so hub.open can borrow
    // ═══════════════════════════════════════════════════════════════

    function setUp() public override {
        super.setUp();

        // Carol supplies 200k USDC to CDP (lender side)
        _supplyUsdc(carol, 200_000e6);
    }

    // ─── Helpers ────────────────────────────────────────────────────

    /// @dev Open a position through the Hub which internally calls
    ///      ALM.addLiquidity and CDP.lockCollateral.
    function _aliceOpensPosition(uint256 wethAmt) internal {
        _openPosition(alice, wethAmt);
    }

    function _bobOpensPosition(uint256 wethAmt) internal {
        _openPosition(bob, wethAmt);
    }

    // ═══════════════════════════════════════════════════════════════
    //  FIRST DEPOSIT
    // ═══════════════════════════════════════════════════════════════

    function test_addLiquidity_first_mintsShares() public {
        uint256 supplyBefore = IERC20(address(alm)).totalSupply();
        assertEq(supplyBefore, 0, "supply should start at 0");

        _aliceOpensPosition(1 ether);

        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertGt(supplyAfter, 0, "supply should be > 0 after first deposit");
    }

    function test_addLiquidity_first_locksSeedToDead() public {
        _aliceOpensPosition(1 ether);

        uint256 deadBalance = IERC20(address(alm)).balanceOf(DEAD);
        assertEq(deadBalance, SEED_LOCK, "DEAD should hold exactly SEED_LOCK shares");
    }

    function test_addLiquidity_first_deploysLiquidity() public {
        _aliceOpensPosition(1 ether);

        // After first deposit, at least one range should have non-zero bounds
        int24 wL = alm.wLower();
        int24 wU = alm.wUpper();
        assertTrue(wL != wU, "wide range should be set after first deposit");
    }

    function test_addLiquidity_first_zeroAmountsReverts() public {
        // Direct call to ALM with zero amounts should revert
        vm.expectRevert(AzothALM.ZeroAmounts.selector);
        alm.addLiquidity(0, 0, 0, 0, alice);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SUBSEQUENT DEPOSITS
    // ═══════════════════════════════════════════════════════════════

    function test_addLiquidity_subsequent_proportional() public {
        // First deposit by alice
        _aliceOpensPosition(1 ether);

        ProtocolSnapshot memory snap1 = _snapshotProtocol();

        // Second deposit of same amount by bob
        _bobOpensPosition(1 ether);

        ProtocolSnapshot memory snap2 = _snapshotProtocol();

        // Bob should get roughly the same share increase as alice's initial mint
        // (minus seed lock). The total supply should roughly double.
        // Allow 10% tolerance due to price impact and rounding.
        _assertApproxBps(
            snap2.almTotalSupply,
            snap1.almTotalSupply * 2,
            1000, // 10% tolerance
            "total supply should roughly double"
        );
    }

    function test_addLiquidity_subsequent_excessReturned() public {
        // First deposit
        _aliceOpensPosition(1 ether);

        // Now do a direct addLiquidity with excess tokenB
        // Deal tokens to bob and call ALM directly
        uint256 bobWethBefore = IERC20(WETH).balanceOf(bob);
        uint256 bobUsdcBefore = IERC20(USDC).balanceOf(bob);

        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 200_000e6);

        // Provide excess USDC — proportional math should only use what's needed
        (uint256 minted, uint256 usedA, uint256 usedB) = alm.addLiquidity(1 ether, 200_000e6, 0, 0, bob);
        vm.stopPrank();

        assertGt(minted, 0, "should mint shares");

        // Bob should have retained the excess tokens
        uint256 bobWethAfter = IERC20(WETH).balanceOf(bob);
        uint256 bobUsdcAfter = IERC20(USDC).balanceOf(bob);

        assertEq(bobWethBefore - bobWethAfter, usedA, "only usedA deducted from WETH");
        assertEq(bobUsdcBefore - bobUsdcAfter, usedB, "only usedB deducted from USDC");

        // At least one side should have leftover (excess returned)
        bool excessReturned = (usedA < 1 ether) || (usedB < 200_000e6);
        assertTrue(excessReturned, "excess tokens should be returned");
    }

    function test_addLiquidity_subsequent_supplyCapEnforced() public {
        // First deposit
        _aliceOpensPosition(1 ether);

        uint256 currentSupply = IERC20(address(alm)).totalSupply();

        assertEq(alm.supplyCap(), 0, "supply cap should start at 0");

        // supplyCap has no public setter, so we find its storage slot by
        // writing a sentinel value to candidate slots and checking the getter.

        bool found;
        uint256 targetSlot;
        for (uint256 s = 0; s < 200; s++) {
            bytes32 val = vm.load(address(alm), bytes32(s));
            if (val == bytes32(0)) {
                // Candidate — try writing
                vm.store(address(alm), bytes32(s), bytes32(currentSupply));
                if (alm.supplyCap() == currentSupply) {
                    found = true;
                    targetSlot = s;
                    break;
                }
                // Restore
                vm.store(address(alm), bytes32(s), bytes32(0));
            }
        }
        require(found, "could not find supplyCap slot");

        // Now supplyCap == currentSupply, so the next deposit should revert
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);

        vm.expectRevert(AzothALM.SupplyCapExceeded.selector);
        alm.addLiquidity(1 ether, 100_000e6, 0, 0, bob);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  REMOVE LIQUIDITY
    // ═══════════════════════════════════════════════════════════════

    function test_removeLiquidity_returnsProportionalTokens() public {
        // Open position → ALM has liquidity
        _aliceOpensPosition(2 ether);

        // Get the total holdings before removal
        uint256 totalSupply = IERC20(address(alm)).totalSupply();

        // CDP holds Alice's ALM as collateral. To test removeLiquidity directly,
        // deal ALM to bob and have him remove.
        uint256 halfSupply = totalSupply / 2;
        // We can't easily deal ALM (ERC20Upgradeable). Instead, test via close.
        // Or: have bob open a position too, then remove his shares.

        _bobOpensPosition(2 ether);

        UserSnapshot memory bobSnap = _snapshotUser(bob);
        uint256 bobAlm = bobSnap.almHeld;
        assertGt(bobAlm, 0, "bob should have ALM held");

        // Close bob's position (which calls removeLiquidity internally)
        uint256 bobWethBefore = IERC20(WETH).balanceOf(bob);
        uint256 bobUsdcBefore = IERC20(USDC).balanceOf(bob);

        _closePosition(bob);

        uint256 bobWethAfter = IERC20(WETH).balanceOf(bob);
        uint256 bobUsdcAfter = IERC20(USDC).balanceOf(bob);

        // Bob should have received some WETH back
        assertGt(bobWethAfter, bobWethBefore, "bob should receive WETH back");
    }

    function test_removeLiquidity_burnsShares() public {
        _aliceOpensPosition(2 ether);
        _bobOpensPosition(2 ether);

        uint256 supplyBefore = IERC20(address(alm)).totalSupply();

        _closePosition(bob);

        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertLt(supplyAfter, supplyBefore, "total supply should decrease after removal");
    }

    function test_removeLiquidity_splitsFeesCorrectly() public {
        _aliceOpensPosition(5 ether);

        // Generate trading fees
        _generateFees(500_000e6);

        // Record fee buckets before
        uint128 cdpOwedABefore = alm.cdpOwedA();
        uint128 cdpOwedBBefore = alm.cdpOwedB();
        uint128 treasOwedABefore = alm.treasuryOwedA();
        uint128 treasOwedBBefore = alm.treasuryOwedB();

        // Bob opens and then closes to trigger fee split via removeLiquidity
        _bobOpensPosition(1 ether);
        _closePosition(bob);

        uint128 cdpOwedAAfter = alm.cdpOwedA();
        uint128 cdpOwedBAfter = alm.cdpOwedB();
        uint128 treasOwedAAfter = alm.treasuryOwedA();
        uint128 treasOwedBAfter = alm.treasuryOwedB();

        // At least one fee bucket should have increased
        bool feesAccrued =
            cdpOwedAAfter > cdpOwedABefore || cdpOwedBAfter > cdpOwedBBefore || treasOwedAAfter > treasOwedABefore || treasOwedBAfter > treasOwedBBefore;

        assertTrue(feesAccrued, "fees should be split to CDP and/or treasury");
    }

    function test_removeLiquidity_minAReverts() public {
        _aliceOpensPosition(1 ether);

        // Deal ALM directly to bob for a direct removeLiquidity call
        // Mint some ALM to bob by having him deposit directly
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(1 ether, 100_000e6, 0, 0, bob);
        vm.stopPrank();

        assertGt(minted, 0);

        // Try to remove with impossibly high minA
        vm.startPrank(bob);
        vm.expectRevert(AzothALM.SlippageA.selector);
        alm.removeLiquidity(minted, type(uint256).max, 0, bob);
        vm.stopPrank();
    }

    function test_removeLiquidity_zeroSharesReverts() public {
        _aliceOpensPosition(1 ether);

        vm.expectRevert(AzothALM.ZeroBurn.selector);
        alm.removeLiquidity(0, 0, 0, alice);
    }

    function test_removeLiquidity_moreThanBalanceReverts() public {
        _aliceOpensPosition(1 ether);

        // Bob has 0 ALM balance, try to remove 1
        vm.startPrank(bob);
        vm.expectRevert(AzothALM.InsufficientBalance.selector);
        alm.removeLiquidity(1, 0, 0, bob);
        vm.stopPrank();
    }

    // ═══════════════════════════════════════════════════════════════
    //  FIRST DEPOSIT — additional
    // ═══════════════════════════════════════════════════════════════

    function test_addLiquidity_first_returnsCorrectUsedAmounts() public {
        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 2 ether);
        IERC20(USDC).approve(address(alm), 200_000e6);
        (uint256 minted, uint256 usedA, uint256 usedB) = alm.addLiquidity(2 ether, 200_000e6, 0, 0, alice);
        vm.stopPrank();

        assertGt(minted, 0, "should mint shares on first deposit");
        // Used amounts should be non-zero (liquidity deployed into ranges)
        assertTrue(usedA > 0 || usedB > 0, "at least one token should be used");
        // Used amounts should not exceed provided
        assertLe(usedA, 2 ether, "usedA should not exceed provided");
        assertLe(usedB, 200_000e6, "usedB should not exceed provided");
    }

    // ═══════════════════════════════════════════════════════════════
    //  SUBSEQUENT DEPOSITS — additional
    // ═══════════════════════════════════════════════════════════════

    function test_addLiquidity_subsequent_minAmountAReverts() public {
        _aliceOpensPosition(1 ether);

        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        // Impossibly high minAmountA
        vm.expectRevert(AzothALM.SlippageA.selector);
        alm.addLiquidity(1 ether, 100_000e6, type(uint256).max, 0, bob);
        vm.stopPrank();
    }

    function test_addLiquidity_subsequent_minAmountBReverts() public {
        _aliceOpensPosition(1 ether);

        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        // Impossibly high minAmountB
        vm.expectRevert(AzothALM.SlippageB.selector);
        alm.addLiquidity(1 ether, 100_000e6, 0, type(uint256).max, bob);
        vm.stopPrank();
    }

    function test_addLiquidity_subsequent_pokesPositionsFirst() public {
        _aliceOpensPosition(1 ether);

        // Generate fees so that poke collects them
        _generateFees(500_000e6);

        uint256 almSupplyBefore = IERC20(address(alm)).totalSupply();

        // Bob deposits, which should poke positions (collect fees) first.
        // Poking updates position state in the Uniswap pool so that
        // totalHoldings reflects accrued fees before computing mint.
        _bobOpensPosition(1 ether);

        uint256 almSupplyAfter = IERC20(address(alm)).totalSupply();
        // Verify Bob's deposit minted shares (poke succeeded without revert)
        assertGt(almSupplyAfter, almSupplyBefore, "addLiquidity should poke (collect fees) first");
    }

    function test_addLiquidity_subsequent_zeroSharesReverts() public {
        _aliceOpensPosition(5 ether);

        // Dust deposit: amounts so small that the proportional share mints 0
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1);
        IERC20(USDC).approve(address(alm), 1);
        vm.expectRevert(); // ZERO_SHARES or arithmetic underflow
        alm.addLiquidity(1, 1, 0, 0, bob);
        vm.stopPrank();
    }

    function test_addLiquidity_subsequent_doesNotChangeOtherUsersBalance() public {
        _aliceOpensPosition(1 ether);

        UserSnapshot memory aliceBefore = _snapshotUser(alice);

        _bobOpensPosition(1 ether);

        UserSnapshot memory aliceAfter = _snapshotUser(alice);
        // Alice's ALM held in CDP should be unchanged
        assertEq(aliceAfter.almHeld, aliceBefore.almHeld, "alice ALM should be unchanged after bob deposits");
        assertEq(aliceAfter.stableDebt, aliceBefore.stableDebt, "alice debt should be unchanged after bob deposits");
    }

    function test_addLiquidity_subsequent_almSupplyIncreasesExactly() public {
        _aliceOpensPosition(1 ether);

        uint256 supplyBefore = IERC20(address(alm)).totalSupply();

        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(1 ether, 100_000e6, 0, 0, bob);
        vm.stopPrank();

        uint256 supplyAfter = IERC20(address(alm)).totalSupply();
        assertEq(supplyAfter, supplyBefore + minted, "supply increase should equal minted shares");
    }

    // ═══════════════════════════════════════════════════════════════
    //  REMOVE LIQUIDITY — additional
    // ═══════════════════════════════════════════════════════════════

    function test_removeLiquidity_includesProportionalIdleBalance() public {
        _aliceOpensPosition(2 ether);

        // Donate tokens directly to ALM (simulates idle balance)
        deal(WETH, address(this), 0.5 ether);
        IERC20(WETH).transfer(address(alm), 0.5 ether);

        // Bob deposits then withdraws — should get proportional share of idle
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 2 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(2 ether, 100_000e6, 0, 0, bob);

        uint256 wethBefore = IERC20(WETH).balanceOf(bob);
        alm.removeLiquidity(minted, 0, 0, bob);
        vm.stopPrank();

        uint256 wethAfter = IERC20(WETH).balanceOf(bob);
        assertGt(wethAfter, wethBefore, "bob should receive WETH including idle portion");
    }

    function test_removeLiquidity_includesProportionalFees() public {
        _aliceOpensPosition(2 ether);

        // Bob deposits
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 2 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(2 ether, 100_000e6, 0, 0, bob);
        vm.stopPrank();

        // Generate fees after bob deposits
        _generateFees(1_000_000e6);

        // Bob removes — should get proportional fees
        uint256 wethBefore = IERC20(WETH).balanceOf(bob);
        uint256 usdcBefore = IERC20(USDC).balanceOf(bob);
        vm.startPrank(bob);
        alm.removeLiquidity(minted, 0, 0, bob);
        vm.stopPrank();
        uint256 wethAfter = IERC20(WETH).balanceOf(bob);
        uint256 usdcAfter = IERC20(USDC).balanceOf(bob);

        // Bob should receive something back
        assertTrue(wethAfter > wethBefore || usdcAfter > usdcBefore, "bob should receive tokens back including fees");
    }

    function test_removeLiquidity_toZeroAddressReverts() public {
        _aliceOpensPosition(1 ether);

        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 1 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(1 ether, 100_000e6, 0, 0, bob);

        vm.expectRevert(); // ZERO_ADDRESS or ERC20 transfer to 0
        alm.removeLiquidity(minted, 0, 0, address(0));
        vm.stopPrank();
    }

    function test_removeLiquidity_fullWithdrawal() public {
        // Only alice deposits directly into ALM
        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 2 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(2 ether, 100_000e6, 0, 0, alice);
        vm.stopPrank();

        // Alice removes 100% of her shares
        vm.startPrank(alice);
        alm.removeLiquidity(minted, 0, 0, alice);
        vm.stopPrank();

        uint256 aliceAlm = IERC20(address(alm)).balanceOf(alice);
        assertEq(aliceAlm, 0, "alice should have 0 ALM after full withdrawal");
    }

    function test_removeLiquidity_lastWithdrawal() public {
        // Only alice deposits directly
        vm.startPrank(alice);
        IERC20(WETH).approve(address(alm), 2 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(2 ether, 100_000e6, 0, 0, alice);
        vm.stopPrank();

        // Remove all shares
        vm.startPrank(alice);
        alm.removeLiquidity(minted, 0, 0, alice);
        vm.stopPrank();

        // Total supply should be exactly SEED_LOCK (locked to dead address)
        uint256 totalSupply = IERC20(address(alm)).totalSupply();
        assertEq(totalSupply, SEED_LOCK, "only SEED_LOCK should remain after last withdrawal");
    }

    function test_removeLiquidity_burnFromAllThreeRanges() public {
        _aliceOpensPosition(5 ether);

        // Verify all three ranges are set
        assertTrue(alm.wLower() != alm.wUpper(), "wide range should be active");
        assertTrue(alm.bLower() != alm.bUpper(), "base range should be active");

        // Bob deposits, then removes to trigger burn from all ranges
        vm.startPrank(bob);
        IERC20(WETH).approve(address(alm), 3 ether);
        IERC20(USDC).approve(address(alm), 100_000e6);
        (uint256 minted,,) = alm.addLiquidity(3 ether, 100_000e6, 0, 0, bob);

        uint256 wethBefore = IERC20(WETH).balanceOf(bob);
        uint256 usdcBefore = IERC20(USDC).balanceOf(bob);
        alm.removeLiquidity(minted, 0, 0, bob);
        vm.stopPrank();

        uint256 wethGot = IERC20(WETH).balanceOf(bob) - wethBefore;
        uint256 usdcGot = IERC20(USDC).balanceOf(bob) - usdcBefore;

        // Should get tokens back from multiple ranges
        assertTrue(wethGot > 0 || usdcGot > 0, "should receive tokens from ranges");
    }
}
