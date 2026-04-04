// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AzothConfig } from "../src/core/registry/AzothConfig.sol";
import { AzothALM } from "../src/core/engine/AzothALM.sol";
import { AzothCDP } from "../src/core/lending/AzothCDP.sol";
import { AzothHub } from "../src/core/hub/AzothHub.sol";
import { IAzothConfig } from "../src/interfaces/IAzothConfig.sol";
import { IAzothALM } from "../src/interfaces/IAzothALM.sol";
import { IAzothCDP } from "../src/interfaces/IAzothCDP.sol";
import { IAzothHub } from "../src/interfaces/IAzothHub.sol";
import { EngineViewer } from "../src/core/engine/EngineViewer.sol";
import { LendingViewer } from "../src/core/lending/LendingViewer.sol";
import { AzothVault } from "../src/core/vault/AzothVault.sol";

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

abstract contract AzothTestBase is Test {
    // ─── Fork constants ──────────────────────────────────────────────
    string constant ARB_RPC = "https://arb-mainnet.g.alchemy.com/v2/y1Fa1Y7JvsDOE5ILzUYdO";
    uint256 constant FORK_BLOCK = 448_166_560;

    // ─── External addresses (Arbitrum mainnet) ───────────────────────
    address constant UNI_POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant FEED_ETH_USD = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant FEED_USDC_USD = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;
    uint24 constant POOL_FEE = 500; // 0.05%

    // ─── Range config (ticks, tickSpacing=10) ────────────────────────
    int24 constant WIDE_RANGE_TICKS = 5310;
    int24 constant BASE_RANGE_TICKS = 2630;
    int24 constant LIMIT_RANGE_TICKS = 490;
    uint24 constant WIDE_WEIGHT_BPS = 1000; // 10% wide, 90% base, rest limit

    // ─── Funding amounts ─────────────────────────────────────────────
    uint256 constant ACTOR_WETH = 100 ether;
    uint256 constant ACTOR_USDC = 300_000e6;

    // ─── Test actors ─────────────────────────────────────────────────
    address deployer;
    address admin;
    address guardian;
    address keeper;
    address alice;
    address bob;
    address carol;
    address dave;
    address eve;
    address attacker;

    // ─── Protocol contracts ──────────────────────────────────────────
    AzothConfig config;
    AzothALM alm;
    AzothCDP cdp;
    AzothHub hub;
    AzothVault public vault;
    EngineViewer engineViewer;
    LendingViewer lendingViewer;

    // ─── Pool identifier ─────────────────────────────────────────────
    bytes32 poolId;

    // ─── Snapshot structs ────────────────────────────────────────────
    struct ProtocolSnapshot {
        uint256 almTotalSupply;
        uint256 cdpTotalAssets;
        uint256 cdpPoolDeposits;
        uint256 cdpPoolBorrowed;
        uint256 cdpPoolAvailable;
        uint256 cdpEarnedFees;
        uint256 cdpTotalCollateral;
        uint256 cdpTotalOwed;
        uint256 hubPoolDepositsVolatile;
        uint256 hubPoolUserCount;
    }

    struct UserSnapshot {
        uint256 wethBalance;
        uint256 usdcBalance;
        uint256 almBalance;
        uint256 depositedVolatile;
        uint256 vaultShares;
        uint48 openedAt;
    }

    // ═════════════════════════════════════════════════════════════════
    //  SETUP
    // ═════════════════════════════════════════════════════════════════

    function setUp() public virtual {
        // 1. Fork Arbitrum
        vm.createSelectFork(ARB_RPC, FORK_BLOCK);

        // 2. Create and label actors
        deployer = makeAddr("deployer");
        admin = makeAddr("admin");
        guardian = makeAddr("guardian");
        keeper = makeAddr("keeper");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");
        dave = makeAddr("dave");
        eve = makeAddr("eve");
        attacker = makeAddr("attacker");

        vm.label(UNI_POOL, "UniV3_WETH_USDC");
        vm.label(SWAP_ROUTER, "SwapRouter02");
        vm.label(WETH, "WETH");
        vm.label(USDC, "USDC");
        vm.label(FEED_ETH_USD, "Feed_ETH_USD");
        vm.label(FEED_USDC_USD, "Feed_USDC_USD");

        // 3. Deploy protocol
        _deployProtocol();

        // 4. Fund actors
        address[10] memory actors = [deployer, admin, guardian, keeper, alice, bob, carol, dave, eve, attacker];
        for (uint256 i; i < actors.length; ++i) {
            // For WETH: give native ETH then wrap, to keep totalSupply consistent
            vm.deal(actors[i], ACTOR_WETH + 1 ether);
            vm.prank(actors[i]);
            (bool ok,) = WETH.call{ value: ACTOR_WETH }("");
            require(ok, "WETH_WRAP_FAILED");
            // For USDC: deal works fine for standard ERC20
            deal(USDC, actors[i], ACTOR_USDC);
        }

        // 5. Pre-approve: Carol and Dave approve CDP for USDC (suppliers)
        vm.startPrank(carol);
        IERC20(USDC).approve(address(cdp), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(dave);
        IERC20(USDC).approve(address(cdp), type(uint256).max);
        vm.stopPrank();

        // 6. Pre-approve: Alice and Bob approve Hub for WETH and USDC (LPs + topUp)
        vm.startPrank(alice);
        IERC20(WETH).approve(address(hub), type(uint256).max);
        IERC20(USDC).approve(address(hub), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        IERC20(WETH).approve(address(hub), type(uint256).max);
        IERC20(USDC).approve(address(hub), type(uint256).max);
        vm.stopPrank();

        // 7. Pre-approve: Eve approves Hub for USDC (liquidator)
        vm.startPrank(eve);
        IERC20(USDC).approve(address(hub), type(uint256).max);
        vm.stopPrank();
    }

    // ═════════════════════════════════════════════════════════════════
    //  PROTOCOL DEPLOYMENT
    // ═════════════════════════════════════════════════════════════════

    function _deployProtocol() internal {
        vm.startPrank(deployer);

        // ── Deploy AzothConfig ───────────────────────────────────────
        AzothConfig configImpl = new AzothConfig();
        config = AzothConfig(address(new ERC1967Proxy(address(configImpl), abi.encodeCall(AzothConfig.initialize, (deployer)))));
        vm.label(address(config), "AzothConfig");

        // ── Pre-compute poolId ──────────────────────────────────────
        poolId = keccak256(abi.encodePacked(UNI_POOL));

        // ── Deploy AzothHub ──────────────────────────────────────────
        AzothHub hubImpl = new AzothHub();
        hub = AzothHub(address(new ERC1967Proxy(address(hubImpl), abi.encodeCall(AzothHub.initialize, (address(config))))));
        vm.label(address(hub), "AzothHub");

        // ── Deploy implementations ────────────────────────────────────
        AzothALM almImpl = new AzothALM();
        AzothCDP cdpImpl = new AzothCDP();

        // ── Pre-compute proxy addresses using CREATE nonce ───────────
        // We need to register pool with ALM/CDP addresses BEFORE init.
        // Strategy: deploy proxies with a dummy init call (won't revert
        // because `initialize` is valid), then register, then the pool
        // data will be available when initialize reads config.

        // Use CREATE2 via vm.computeCreateAddress to predict, or simply:
        // 1. Deploy ALM proxy uninitialized using a workaround:
        //    Pass a valid init call. But ALM.initialize needs poolId to exist in config.
        //    Chicken-and-egg.
        //
        // Solution: Register pool with placeholder addresses first, deploy,
        //           then update pool entry. But registerPool doesn't allow re-registration.
        //
        // Better: Use vm.etch to deploy proxies at known addresses.
        // Simplest: Deploy a bare proxy wrapper that allows empty init.

        // Actually simplest: use forge's vm to deploy at predicted addresses
        // Let's compute the create addresses and register first.

        // Impls already deployed above, so next creates are just proxies
        uint64 nonce = vm.getNonce(deployer);
        address predictedAlm = vm.computeCreateAddress(deployer, nonce);
        address predictedCdp = vm.computeCreateAddress(deployer, nonce + 1);

        // Register pool with predicted addresses
        config.registerPool(
            IAzothConfig.RegisterPoolParams({
                uniPool: UNI_POOL,
                volatile: WETH,
                stable: USDC,
                engine: predictedAlm,
                lending: predictedCdp,
                engineViewer: address(0),
                lendingViewer: address(0),
                vault: address(0),
                feedVolatile: FEED_ETH_USD,
                feedStable: FEED_USDC_USD,
                wideRangeTicks: WIDE_RANGE_TICKS,
                baseRangeTicks: BASE_RANGE_TICKS,
                limitRangeTicks: LIMIT_RANGE_TICKS,
                wideWeightBps: WIDE_WEIGHT_BPS
            })
        );

        // Deploy ALM proxy with init data (pool is now registered)
        alm = AzothALM(
            address(new ERC1967Proxy(address(almImpl), abi.encodeCall(AzothALM.initialize, (address(config), poolId, "Azoth ALM WETH/USDC", "azALM"))))
        );
        require(address(alm) == predictedAlm, "ALM address mismatch");
        vm.label(address(alm), "AzothALM");

        // Deploy CDP proxy with init data
        cdp = AzothCDP(
            address(new ERC1967Proxy(address(cdpImpl), abi.encodeCall(AzothCDP.initialize, (address(config), poolId, USDC, "Azoth CDP USDC", "azCDP"))))
        );
        require(address(cdp) == predictedCdp, "CDP address mismatch");
        vm.label(address(cdp), "AzothCDP");

        // ── Deploy AzothVault ─────────────────────────────────────────
        AzothVault vaultImpl = new AzothVault();
        vault = AzothVault(
            address(new ERC1967Proxy(address(vaultImpl), abi.encodeCall(AzothVault.initialize, (address(config), poolId, "Azoth Vault WETH/USDC", "azVault"))))
        );
        vm.label(address(vault), "AzothVault");

        // Set vault in config
        config.setPoolVault(poolId, address(vault));

        // ── Deploy viewers ───────────────────────────────────────────
        engineViewer = new EngineViewer(address(alm), UNI_POOL, address(config), poolId);
        lendingViewer = new LendingViewer(address(cdp), address(config), poolId);
        vm.label(address(engineViewer), "EngineViewer");
        vm.label(address(lendingViewer), "LendingViewer");

        // Set viewers in config (needed by Lens)
        config.setPoolViewers(poolId, address(engineViewer), address(lendingViewer));

        // ── Configure registry ───────────────────────────────────────
        config.setHub(address(hub));
        config.setTreasury(deployer);
        config.setKeeper(keeper, true);
        config.setSwapRouter(SWAP_ROUTER, true);
        vault.setSwapRouter(SWAP_ROUTER);

        vm.stopPrank();
    }

    // ═════════════════════════════════════════════════════════════════
    //  SWAP HELPERS
    // ═════════════════════════════════════════════════════════════════

    function _swapExact(address tokenIn, address tokenOut, uint256 amountIn, address recipient) internal returns (uint256 amountOut) {
        IERC20(tokenIn).approve(SWAP_ROUTER, amountIn);
        amountOut = ISwapRouter02(SWAP_ROUTER).exactInputSingle(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: POOL_FEE,
                recipient: recipient,
                amountIn: amountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
    }

    /// @dev Round-trip swap to generate fees without moving price.
    ///      Uses a fresh address so it does not interfere with test actors.
    function _generateFees(uint256 usdcVolume) internal {
        address feeBot = makeAddr("feeBot");
        deal(USDC, feeBot, usdcVolume);

        vm.startPrank(feeBot);

        // USDC -> WETH
        uint256 wethOut = _swapExact(USDC, WETH, usdcVolume, feeBot);

        // WETH -> USDC (round trip)
        _swapExact(WETH, USDC, wethOut, feeBot);

        vm.stopPrank();
    }

    /// @dev Big WETH -> USDC swap to crash ETH price.
    function _crashPrice(uint256 wethAmount) internal {
        address whale = makeAddr("crashWhale");
        deal(WETH, whale, wethAmount);

        vm.startPrank(whale);
        _swapExact(WETH, USDC, wethAmount, whale);
        vm.stopPrank();
    }

    /// @dev Big USDC -> WETH swap to pump ETH price.
    function _pumpPrice(uint256 usdcAmount) internal {
        address whale = makeAddr("pumpWhale");
        deal(USDC, whale, usdcAmount);

        vm.startPrank(whale);
        _swapExact(USDC, WETH, usdcAmount, whale);
        vm.stopPrank();
    }

    /// @dev Mock the Chainlink ETH/USD feed to return a specific price (8 decimals).
    ///      Useful for simulating oracle price drops in fork tests where Chainlink is frozen.
    function _mockEthPrice(uint256 priceUsd8dec) internal {
        // The feed returns 18-decimal answers (Arbitrum Chainlink feeds)
        // But let's read the actual feed decimals to be safe
        (bool ok, bytes memory data) = FEED_ETH_USD.staticcall(abi.encodeWithSignature("decimals()"));
        require(ok, "decimals call failed");
        uint8 feedDec = abi.decode(data, (uint8));

        // Scale the price to the feed's decimals
        int256 answer = int256(priceUsd8dec * 10 ** (feedDec - 8));

        vm.mockCall(FEED_ETH_USD, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), answer, block.timestamp, block.timestamp, uint80(1)));
    }

    /// @dev Crash the pool price AND mock Chainlink oracle to match.
    ///      Use this for liquidation tests where health factor depends on Chainlink.
    function _crashPriceAndOracle(uint256 wethAmount, uint256 newEthPriceUsd8dec) internal {
        _crashPrice(wethAmount);
        _mockEthPrice(newEthPriceUsd8dec);
    }

    // ═════════════════════════════════════════════════════════════════
    //  SNAPSHOT HELPERS
    // ═════════════════════════════════════════════════════════════════

    function _snapshotProtocol() internal view returns (ProtocolSnapshot memory s) {
        s.almTotalSupply = IERC20(address(alm)).totalSupply();
        s.cdpTotalAssets = cdp.totalAssets();
        s.cdpPoolDeposits = cdp.poolDeposits();
        s.cdpPoolBorrowed = cdp.poolBorrowed();
        s.cdpPoolAvailable = cdp.poolAvailable();
        s.cdpEarnedFees = cdp.earnedFeesStable();
        s.cdpTotalCollateral = cdp.totalCollateralALM();
        s.cdpTotalOwed = cdp.totalOwedStable();
        s.hubPoolDepositsVolatile = hub.poolTotalDepositsVolatile(poolId);
        s.hubPoolUserCount = hub.poolUserCount(poolId);
    }

    function _snapshotUser(address user) internal view returns (UserSnapshot memory s) {
        s.wethBalance = IERC20(WETH).balanceOf(user);
        s.usdcBalance = IERC20(USDC).balanceOf(user);
        s.almBalance = IERC20(address(alm)).balanceOf(user);
        (s.depositedVolatile, s.vaultShares, s.openedAt) = hub.stakes(user, poolId);
    }

    // ═════════════════════════════════════════════════════════════════
    //  HIGH-LEVEL PROTOCOL HELPERS
    // ═════════════════════════════════════════════════════════════════

    function _openPosition(address user, uint256 wethAmount) internal {
        vm.startPrank(user);
        IERC20(WETH).approve(address(hub), wethAmount);
        hub.open(poolId, wethAmount, 0);
        vm.stopPrank();
    }

    function _closePosition(address user) internal {
        vm.startPrank(user);
        hub.close(poolId, 0);
        vm.stopPrank();
    }

    function _supplyUsdc(address user, uint256 usdcAmount) internal {
        vm.startPrank(user);
        IERC20(USDC).approve(address(cdp), usdcAmount);
        cdp.deposit(usdcAmount, user);
        vm.stopPrank();
    }

    function _topUpCollateral(address user, uint256 wethAmount, uint256 usdcAmount) internal {
        vm.startPrank(user);
        if (wethAmount > 0) IERC20(WETH).approve(address(hub), wethAmount);
        if (usdcAmount > 0) IERC20(USDC).approve(address(hub), usdcAmount);
        hub.topUp(poolId, wethAmount, usdcAmount);
        vm.stopPrank();
    }

    function _payDownDebt(address user, uint256 usdcAmount) internal {
        vm.startPrank(user);
        IERC20(USDC).approve(address(hub), usdcAmount);
        hub.payDown(poolId, usdcAmount);
        vm.stopPrank();
    }

    function _rebalance() internal {
        vm.prank(keeper);
        alm.executeRebalance();
    }

    function _harvestFees() internal {
        vm.prank(keeper);
        cdp.harvestFees();
    }

    function _liquidatePosition(address liquidator, address user, uint256 repayAmount) internal {
        vm.startPrank(liquidator);
        IERC20(USDC).approve(address(hub), repayAmount);
        hub.liquidate(poolId, user, repayAmount);
        vm.stopPrank();
    }

    // ═════════════════════════════════════════════════════════════════
    //  ASSERTION HELPERS
    // ═════════════════════════════════════════════════════════════════

    /// @dev Assert that `actual` is within `toleranceBps` basis points of `expected`.
    function _assertApproxBps(uint256 actual, uint256 expected, uint256 toleranceBps, string memory label) internal pure {
        if (expected == 0) {
            require(actual == 0, string.concat(label, ": expected 0"));
            return;
        }
        uint256 diff = actual > expected ? actual - expected : expected - actual;
        uint256 maxDiff = (expected * toleranceBps) / 10_000;
        require(diff <= maxDiff, string.concat(label, ": outside tolerance"));
    }
}
