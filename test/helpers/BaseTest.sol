// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { Athanor } from "../../src/vault/Athanor.sol";
import { Transmuter } from "../../src/alm/Transmuter.sol";
import { Arcanum } from "../../src/cdp/Arcanum.sol";
import { Pythia } from "../../src/oracle/Pythia.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IAthanor } from "../../src/interfaces/IAthanor.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";
import { SwapHelper } from "./SwapHelper.sol";

/// @notice Shared test base — deploys full Azoth stack on Arbitrum fork.
abstract contract BaseTest is Test {
    Athanor public vault;
    Transmuter public alm;
    Arcanum public cdp;
    Pythia public oracle;
    SwapHelper public swapHelper;

    address constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;

    uint256 constant WAD = 1e18;

    address owner;
    address keeper = address(0x1111);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address supplier = address(0x5099);

    function setUp() public virtual {
        vm.createSelectFork(vm.envString("ARB_RPC_URL"), vm.envUint("FORK_BLOCK_NUMBER"));
        owner = address(this);

        // Deploy stack
        oracle = Pythia(address(new ERC1967Proxy(address(new Pythia()), abi.encodeCall(Pythia.initialize, (owner)))));
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        alm = Transmuter(
            address(
                new ERC1967Proxy(
                    address(new Transmuter()),
                    abi.encodeCall(
                        Transmuter.initialize, (POOL, owner, keeper, 2230, 2230, 5300, 5300, 490, 490, 100_000, 100_000, 3600, 500, 600, type(uint256).max)
                    )
                )
            )
        );

        cdp = Arcanum(
            address(new ERC1967Proxy(address(new Arcanum()), abi.encodeCall(Arcanum.initialize, (USDC, address(alm), address(oracle), 6, 1.3e18, owner))))
        );

        vault = Athanor(
            address(
                new ERC1967Proxy(
                    address(new Athanor()), abi.encodeCall(Athanor.initialize, (WETH, USDC, address(alm), address(cdp), address(oracle), 6, address(0), owner))
                )
            )
        );

        alm.setVault(address(vault));
        alm.setCDP(address(cdp));
        alm.setKeeper(keeper);
        cdp.setAuthorizedBorrower(address(vault), true);
        cdp.setVolatileAsset(WETH);

        swapHelper = new SwapHelper(POOL);

        // Seed CDP
        deal(USDC, supplier, 500_000e6);
        vm.startPrank(supplier);
        IERC20(USDC).approve(address(cdp), 500_000e6);
        cdp.supply(500_000e6);
        vm.stopPrank();
    }

    // ─── Helpers ───

    function _depositAsUser(address user, uint256 wethAmount) internal returns (uint256 shares) {
        deal(WETH, user, wethAmount);
        vm.startPrank(user);
        IERC20(WETH).approve(address(vault), wethAmount);
        shares = vault.deposit(wethAmount, user);
        vm.stopPrank();
    }

    function _rebalance() internal {
        vm.warp(block.timestamp + 3601);
        vm.prank(keeper);
        alm.rebalance();
    }

    /// @notice Execute swaps on the pool to generate trading fees.
    /// Does round-trip swaps so price stays roughly the same.
    function _generateFees(uint256 wethVolume) internal {
        // Swap WETH → USDC
        deal(WETH, address(this), wethVolume);
        IERC20(WETH).approve(address(swapHelper), wethVolume);
        swapHelper.swap0For1(wethVolume);

        // Swap USDC → WETH (use all received USDC)
        uint256 usdcBal = IERC20(USDC).balanceOf(address(this));
        IERC20(USDC).approve(address(swapHelper), usdcBal);
        swapHelper.swap1For0(usdcBal);
    }

    function _getETHPrice() internal view returns (uint256) {
        return oracle.getPrice(WETH);
    }

    function _almSharePriceUSD() internal view returns (uint256) {
        (uint256 t0, uint256 t1) = alm.getTotalAmounts();
        uint256 totalValueUSD = oracle.getValueUSD(WETH, t0) + oracle.getValueUSD(USDC, t1);
        uint256 supply = alm.totalSupply();
        if (supply == 0) return 0;
        return (totalValueUSD * WAD) / supply;
    }

    function _vaultSharePriceUSD() internal view returns (uint256) {
        uint256 equity = vault.totalEquityUSD();
        uint256 supply = vault.totalSupply();
        if (supply == 0) return 0;
        return (equity * WAD) / supply;
    }

    /// @notice Mock Chainlink ETH/USD feed to simulate price changes.
    /// @param newPriceUSD ETH price in USD with 8 decimals (Chainlink format), e.g., 2000_00000000 = $2000.
    function _mockETHPrice(int256 newPriceUSD) internal {
        vm.mockCall(ETH_USD_FEED, abi.encodeWithSignature("latestRoundData()"), abi.encode(uint80(1), newPriceUSD, block.timestamp, block.timestamp, uint80(1)));
    }
}
