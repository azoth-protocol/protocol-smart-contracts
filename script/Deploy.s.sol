// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AzothConfig } from "../src/core/registry/AzothConfig.sol";
import { AzothALM } from "../src/core/engine/AzothALM.sol";
import { AzothCDP } from "../src/core/lending/AzothCDP.sol";
import { AzothHub } from "../src/core/hub/AzothHub.sol";
import { EngineViewer } from "../src/core/engine/EngineViewer.sol";
import { LendingViewer } from "../src/core/lending/LendingViewer.sol";
import { HubViewer } from "../src/core/hub/HubViewer.sol";
import { AzothLens } from "../src/periphery/AzothLens.sol";

contract Deploy is Script {
    // ─── Arbitrum mainnet addresses ──────────────────────────────
    address constant UNI_POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0; // WETH/USDC 0.05%
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant FEED_ETH = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921;
    address constant FEED_USDC = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd;
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    // ─── Range config (tickSpacing = 10 for 0.05% pool) ──────────
    int24 constant WIDE_RANGE = 5310;
    int24 constant BASE_RANGE = 2630;
    int24 constant LIMIT_RANGE = 490;
    uint24 constant WIDE_WEIGHT = 3000; // 30%

    // ─── Seed amounts ────────────────────────────────────────────
    uint256 constant SEED_USDC = 30e6; // 30 USDC
    uint256 constant SEED_WETH = 0.005 ether; // 0.005 WETH

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        console.log("Deployer:", deployer);
        console.log("WETH balance:", IERC20(WETH).balanceOf(deployer));
        console.log("USDC balance:", IERC20(USDC).balanceOf(deployer));

        vm.startBroadcast(pk);

        // ═══════════════════════════════════════════════════════════
        //  1. Deploy AzothConfig (proxy)
        // ═══════════════════════════════════════════════════════════
        AzothConfig configImpl = new AzothConfig();
        AzothConfig config = AzothConfig(address(new ERC1967Proxy(address(configImpl), abi.encodeCall(AzothConfig.initialize, (deployer)))));
        console.log("AzothConfig:", address(config));

        // ═══════════════════════════════════════════════════════════
        //  2. Deploy AzothHub (proxy)
        // ═══════════════════════════════════════════════════════════
        AzothHub hubImpl = new AzothHub();
        AzothHub hub = AzothHub(address(new ERC1967Proxy(address(hubImpl), abi.encodeCall(AzothHub.initialize, (address(config))))));
        console.log("AzothHub:", address(hub));

        // ═══════════════════════════════════════════════════════════
        //  3. Pre-compute ALM & CDP proxy addresses
        // ═══════════════════════════════════════════════════════════
        bytes32 poolId = keccak256(abi.encodePacked(UNI_POOL));
        uint64 nonce = vm.getNonce(deployer);
        address predictedAlm = vm.computeCreateAddress(deployer, nonce);
        address predictedCdp = vm.computeCreateAddress(deployer, nonce + 1);

        // ═══════════════════════════════════════════════════════════
        //  4. Register pool (with predicted ALM/CDP addresses)
        // ═══════════════════════════════════════════════════════════
        config.registerPool(
            UNI_POOL,
            WETH,
            USDC,
            predictedAlm,
            predictedCdp,
            address(0), // engineViewer (set later)
            address(0), // lendingViewer (set later)
            FEED_ETH,
            FEED_USDC,
            WIDE_RANGE,
            BASE_RANGE,
            LIMIT_RANGE,
            WIDE_WEIGHT
        );

        // ═══════════════════════════════════════════════════════════
        //  5. Deploy AzothALM (proxy)
        // ═══════════════════════════════════════════════════════════
        AzothALM almImpl = new AzothALM();
        AzothALM alm = AzothALM(
            address(new ERC1967Proxy(address(almImpl), abi.encodeCall(AzothALM.initialize, (address(config), poolId, "Azoth ALM WETH/USDC", "azALM"))))
        );
        require(address(alm) == predictedAlm, "ALM address mismatch");
        console.log("AzothALM:", address(alm));

        // ═══════════════════════════════════════════════════════════
        //  6. Deploy AzothCDP (proxy)
        // ═══════════════════════════════════════════════════════════
        AzothCDP cdpImpl = new AzothCDP();
        AzothCDP cdp = AzothCDP(
            address(new ERC1967Proxy(address(cdpImpl), abi.encodeCall(AzothCDP.initialize, (address(config), poolId, USDC, "Azoth CDP USDC", "azCDP"))))
        );
        require(address(cdp) == predictedCdp, "CDP address mismatch");
        console.log("AzothCDP:", address(cdp));

        // ═══════════════════════════════════════════════════════════
        //  7. Deploy viewers (immutable, not proxied)
        // ═══════════════════════════════════════════════════════════
        EngineViewer engineViewer = new EngineViewer(address(alm), UNI_POOL, address(config), poolId);
        LendingViewer lendingViewer = new LendingViewer(address(cdp), address(config), poolId);
        HubViewer hubViewer = new HubViewer(address(hub), address(config));
        AzothLens lens = new AzothLens(address(config), address(hubViewer));

        console.log("EngineViewer:", address(engineViewer));
        console.log("LendingViewer:", address(lendingViewer));
        console.log("HubViewer:", address(hubViewer));
        console.log("AzothLens:", address(lens));

        // ═══════════════════════════════════════════════════════════
        //  8. Configure registry
        // ═══════════════════════════════════════════════════════════
        config.setHub(address(hub));
        config.setTreasury(deployer);
        config.setKeeper(deployer, true);
        config.setSwapRouter(SWAP_ROUTER, true);

        // ═══════════════════════════════════════════════════════════
        //  9. Seed CDP with 30 USDC
        // ═══════════════════════════════════════════════════════════
        IERC20(USDC).approve(address(cdp), SEED_USDC);
        cdp.deposit(SEED_USDC, deployer);
        console.log("Seeded CDP with 30 USDC");

        // ═══════════════════════════════════════════════════════════
        //  10. Deposit 0.005 WETH into vault (open position via Hub)
        // ═══════════════════════════════════════════════════════════
        IERC20(WETH).approve(address(hub), SEED_WETH);
        hub.open(poolId, SEED_WETH, 0);
        console.log("Deposited 0.005 WETH via Hub");

        vm.stopBroadcast();

        // ─── Summary ─────────────────────────────────────────────
        console.log("");
        console.log("=== Deployment Complete ===");
        console.log("Pool ID:", vm.toString(poolId));
    }
}
