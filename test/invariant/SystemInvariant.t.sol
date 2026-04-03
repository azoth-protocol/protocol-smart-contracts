// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";

contract InvariantHandler is AzothTestBase {
    uint256 public ghost_totalSupplied;
    uint256 public ghost_openCount;
    uint256 public ghost_closeCount;
    uint256 public ghost_topUpCount;
    uint256 public ghost_payDownCount;

    // Track which actors have open positions
    bool public aliceHasPosition;
    bool public bobHasPosition;

    // ─── Public accessors for inherited internal state ───────────────
    function getAlm() external view returns (AzothALM) {
        return alm;
    }

    function getCdp() external view returns (AzothCDP) {
        return cdp;
    }

    function getHub() external view returns (AzothHub) {
        return hub;
    }

    function getConfig() external view returns (AzothConfig) {
        return config;
    }

    function getPoolId() external view returns (bytes32) {
        return poolId;
    }

    function getAlice() external view returns (address) {
        return alice;
    }

    function getBob() external view returns (address) {
        return bob;
    }

    function getVault() external view returns (AzothVault) {
        return vault;
    }

    function setUp() public override {
        super.setUp();
        // Bootstrap the pool with USDC supply
        _supplyUsdc(carol, 200_000e6);
        ghost_totalSupplied = 200_000e6;
    }

    function handler_supplyUsdc(uint256 amount) external {
        amount = bound(amount, 1_000e6, 50_000e6);
        uint256 balance = IERC20(USDC).balanceOf(dave);
        if (balance < amount) return;

        _supplyUsdc(dave, amount);
        ghost_totalSupplied += amount;
    }

    function handler_openAlice(uint256 amount) external {
        if (aliceHasPosition) return;
        amount = bound(amount, 0.01 ether, 5 ether);

        uint256 available = cdp.poolAvailable();
        if (available < 10_000e6) return;

        try this.tryOpenPosition(alice, amount) {
            aliceHasPosition = true;
            ghost_openCount++;
        } catch { }
    }

    function handler_openBob(uint256 amount) external {
        if (bobHasPosition) return;
        amount = bound(amount, 0.01 ether, 5 ether);

        uint256 available = cdp.poolAvailable();
        if (available < 10_000e6) return;

        try this.tryOpenPosition(bob, amount) {
            bobHasPosition = true;
            ghost_openCount++;
        } catch { }
    }

    function handler_closeAlice() external {
        if (!aliceHasPosition) return;

        try this.tryClosePosition(alice) {
            aliceHasPosition = false;
            ghost_closeCount++;
        } catch { }
    }

    function handler_closeBob() external {
        if (!bobHasPosition) return;

        try this.tryClosePosition(bob) {
            bobHasPosition = false;
            ghost_closeCount++;
        } catch { }
    }

    function handler_topUpAlice(uint256 amount) external {
        if (!aliceHasPosition) return;
        amount = bound(amount, 0.01 ether, 1 ether);

        uint256 balance = IERC20(WETH).balanceOf(alice);
        if (balance < amount) return;

        try this.tryTopUp(alice, amount) {
            ghost_topUpCount++;
        } catch { }
    }

    function handler_payDownAlice(uint256 amount) external {
        if (!aliceHasPosition) return;

        (, uint256 debt) = cdp.debts(address(vault));
        if (debt == 0) return;
        amount = bound(amount, 1e6, debt);

        uint256 balance = IERC20(USDC).balanceOf(alice);
        if (balance < amount) return;

        try this.tryPayDown(alice, amount) {
            ghost_payDownCount++;
        } catch { }
    }

    // ─── External wrappers (so we can try/catch) ────────────────────

    function tryOpenPosition(address user, uint256 amount) external {
        _openPosition(user, amount);
    }

    function tryClosePosition(address user) external {
        _closePosition(user);
    }

    function tryTopUp(address user, uint256 amount) external {
        _topUpCollateral(user, amount, 0);
    }

    function tryPayDown(address user, uint256 amount) external {
        _payDownDebt(user, amount);
    }
}

contract SystemInvariantTest is AzothTestBase {
    InvariantHandler handler;

    function setUp() public override {
        super.setUp();
        // Bootstrap
        _supplyUsdc(carol, 200_000e6);

        handler = new InvariantHandler();
        handler.setUp();

        targetContract(address(handler));

        // Only target handler functions
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = InvariantHandler.handler_supplyUsdc.selector;
        selectors[1] = InvariantHandler.handler_openAlice.selector;
        selectors[2] = InvariantHandler.handler_openBob.selector;
        selectors[3] = InvariantHandler.handler_closeAlice.selector;
        selectors[4] = InvariantHandler.handler_closeBob.selector;
        selectors[5] = InvariantHandler.handler_topUpAlice.selector;
        selectors[6] = InvariantHandler.handler_payDownAlice.selector;
        selectors[7] = InvariantHandler.handler_payDownAlice.selector;

        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    // ─── Invariant: poolBorrowed + poolAvailable == poolDeposits ────
    function invariant_poolAccounting() public view {
        AzothCDP handlerCdp = handler.getCdp();
        uint256 borrowed = handlerCdp.poolBorrowed();
        uint256 available = handlerCdp.poolAvailable();
        uint256 deposits = handlerCdp.poolDeposits();

        assertEq(borrowed + available, deposits, "poolBorrowed + poolAvailable != poolDeposits");
    }

    // ─── Invariant: ALM totalSupply >= seed lock (1000) ────────────
    function invariant_almSupplyBacking() public view {
        uint256 supply = IERC20(address(handler.getAlm())).totalSupply();
        // If any position was ever opened, supply should be >= seed lock
        if (handler.ghost_openCount() > 0) {
            assertGe(supply, 1000, "ALM supply below seed lock");
        }
    }

    // ─── Invariant: totalCollateralALM == CDP's ALM balance ─────────
    function invariant_collateralTracking() public view {
        AzothCDP handlerCdp = handler.getCdp();
        uint256 totalCollateral = handlerCdp.totalCollateralALM();

        uint256 cdpAlmBalance = IERC20(address(handler.getAlm())).balanceOf(address(handlerCdp));
        assertEq(totalCollateral, cdpAlmBalance, "totalCollateralALM != CDP ALM balance");
    }

    // ─── Invariant: totalOwedStable == poolBorrowed ────────────────
    function invariant_debtTracking() public view {
        AzothCDP handlerCdp = handler.getCdp();
        assertEq(handlerCdp.totalOwedStable(), handlerCdp.poolBorrowed(), "totalOwedStable != poolBorrowed");
    }

    // ─── Invariant: no phantom ALM (known holders <= supply) ───────
    function invariant_noPhantomALM() public view {
        AzothALM handlerAlm = handler.getAlm();
        uint256 supply = IERC20(address(handlerAlm)).totalSupply();

        if (supply == 0) return;

        address dead = 0x000000000000000000000000000000000000dEaD;
        uint256 deadBal = IERC20(address(handlerAlm)).balanceOf(dead);
        uint256 cdpBal = IERC20(address(handlerAlm)).balanceOf(address(handler.getCdp()));
        uint256 hubBal = IERC20(address(handlerAlm)).balanceOf(address(handler.getHub()));
        uint256 vaultBal = IERC20(address(handlerAlm)).balanceOf(address(handler.getVault()));
        uint256 almSelfBal = IERC20(address(handlerAlm)).balanceOf(address(handlerAlm));

        uint256 knownHolders = deadBal + cdpBal + hubBal + vaultBal + almSelfBal;
        assertLe(knownHolders, supply, "known holders exceed supply");
    }

    // ─── Invariant: CDP solvency (poolAvailable <= USDC balance) ───
    function invariant_cdpSolvency() public view {
        AzothCDP handlerCdp = handler.getCdp();
        uint256 available = handlerCdp.poolAvailable();
        uint256 cdpUsdcBalance = IERC20(USDC).balanceOf(address(handlerCdp));

        assertLe(available, cdpUsdcBalance, "poolAvailable > actual USDC balance");
    }

    // ─── Invariant: pool user count matches tracked positions ──────
    function invariant_noOrphanedDebt() public view {
        AzothHub handlerHub = handler.getHub();
        uint256 userCount = handlerHub.poolUserCount(handler.getPoolId());

        uint256 expectedMin = 0;
        if (handler.aliceHasPosition()) expectedMin++;
        if (handler.bobHasPosition()) expectedMin++;

        assertEq(userCount, expectedMin, "user count mismatch with tracked positions");
    }
}
