// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { Pythia } from "../../src/oracle/Pythia.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { AzothErrors } from "../../src/libraries/AzothErrors.sol";

/// @title Pythia (Oracle) Unit Tests
contract PythiaTest is Test {
    Pythia oracle;

    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;

    function setUp() public {
        vm.createSelectFork(vm.envString("ARB_RPC_URL"), vm.envUint("FORK_BLOCK_NUMBER"));
        Pythia impl = new Pythia();
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), abi.encodeCall(Pythia.initialize, (address(this))));
        oracle = Pythia(address(proxy));
    }

    function test_setOracle_ETH() public {
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        uint256 price = oracle.getPrice(WETH);
        assertGt(price, 500e18, "ETH price should be >$500");
        assertLt(price, 20_000e18, "ETH price should be <$20000");
    }

    function test_setOracle_USDC() public {
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);
        uint256 price = oracle.getPrice(USDC);
        assertGt(price, 0.9e18, "USDC price should be >$0.90");
        assertLt(price, 1.1e18, "USDC price should be <$1.10");
    }

    function test_getValueUSD() public {
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        uint256 ethValue = oracle.getValueUSD(WETH, 1e18);
        assertGt(ethValue, 500e18, "1 WETH should be worth >$500");
        assertLt(ethValue, 20_000e18, "1 WETH should be worth <$20000");

        uint256 usdcValue = oracle.getValueUSD(USDC, 3000e6);
        assertGt(usdcValue, 2900e18, "3000 USDC should be worth >$2900");
        assertLt(usdcValue, 3100e18, "3000 USDC should be worth <$3100");
    }

    function test_revert_oracleNotSet() public {
        vm.expectRevert(AzothErrors.OracleNotSet.selector);
        oracle.getPrice(address(0xdead));
    }

    function test_revert_nonOwnerCannotSet() public {
        vm.prank(address(0xbeef));
        vm.expectRevert();
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
    }

    function test_upgradeability() public {
        Pythia newImpl = new Pythia();
        oracle.upgradeToAndCall(address(newImpl), "");

        // Oracle still works after upgrade
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        uint256 price = oracle.getPrice(WETH);
        assertGt(price, 500e18, "Should still return valid price after upgrade");
        assertLt(price, 20_000e18, "Should still return valid price after upgrade");
    }
}
