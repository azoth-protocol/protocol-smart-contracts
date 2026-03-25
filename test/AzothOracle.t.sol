// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";
import { AzothOracle } from "../src/AzothOracle.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { AzothErrors } from "../src/libraries/AzothErrors.sol";

contract AzothOracleTest is Test {
    AzothOracle oracle;

    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;

    function setUp() public {
        // Fork Arbitrum mainnet
        vm.createSelectFork("https://arb-mainnet.g.alchemy.com/v2/ipLeNjEGfWshTmU4wocLc", 445441371);

        // Deploy behind proxy
        AzothOracle impl = new AzothOracle();
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), abi.encodeCall(AzothOracle.initialize, (address(this))));
        oracle = AzothOracle(address(proxy));
    }

    function test_setOracle_ETH() public {
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);

        uint256 price = oracle.getPrice(WETH);
        // ETH price should be roughly $1000-$10000 range
        assertGt(price, 500e18, "ETH price too low");
        assertLt(price, 20_000e18, "ETH price too high");

        emit log_named_decimal_uint("ETH/USD price", price, 18);
    }

    function test_setOracle_USDC() public {
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        uint256 price = oracle.getPrice(USDC);
        // USDC should be ~$1
        assertGt(price, 0.9e18, "USDC price too low");
        assertLt(price, 1.1e18, "USDC price too high");

        emit log_named_decimal_uint("USDC/USD price", price, 18);
    }

    function test_getValueUSD() public {
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        oracle.setOracle(USDC, USDC_USD_FEED, 86400, 6);

        // 1 WETH → should be ~$2000-$5000 in USD
        uint256 ethValue = oracle.getValueUSD(WETH, 1e18);
        assertGt(ethValue, 500e18);
        assertLt(ethValue, 20_000e18);
        emit log_named_decimal_uint("1 WETH value USD", ethValue, 18);

        // 3000 USDC → should be ~$3000
        uint256 usdcValue = oracle.getValueUSD(USDC, 3000e6);
        assertGt(usdcValue, 2900e18);
        assertLt(usdcValue, 3100e18);
        emit log_named_decimal_uint("3000 USDC value USD", usdcValue, 18);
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
        // Deploy a new implementation
        AzothOracle newImpl = new AzothOracle();

        // Owner can upgrade
        oracle.upgradeToAndCall(address(newImpl), "");

        // Oracle still works after upgrade
        oracle.setOracle(WETH, ETH_USD_FEED, 86400, 18);
        uint256 price = oracle.getPrice(WETH);
        assertGt(price, 500e18);
    }
}
