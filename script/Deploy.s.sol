// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AzothConfig } from "../src/core/registry/AzothConfig.sol";
import { IAzothConfig } from "../src/interfaces/IAzothConfig.sol";
import { AzothALM } from "../src/core/engine/AzothALM.sol";
import { AzothCDP } from "../src/core/lending/AzothCDP.sol";
import { AzothHub } from "../src/core/hub/AzothHub.sol";
import { AzothVault } from "../src/core/vault/AzothVault.sol";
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
    address constant OWNER = 0x87417D0e2EEE919985C0E94903804a5f11Ab81eA;

    // ─── Range config (tickSpacing = 10 for 0.05% pool) ──────────
    int24 constant WIDE_RANGE = 5310;
    int24 constant BASE_RANGE = 2630;
    int24 constant LIMIT_RANGE = 490;
    uint24 constant WIDE_WEIGHT = 1000; // 10% to wide, 90% to base, rest to limit

    // ─── Seed amounts (small — deployer key is throwaway) ────────
    uint256 constant SEED_USDC = 1e6; // 10 USDC
    uint256 constant SEED_WETH = 0.000097 ether; // 0.001 WETH

    function run() external {
        uint256 pk = uint256(vm.envBytes32("PRIVATE_KEY"));
        address deployer = vm.addr(pk);

        console.log("Deployer:", deployer);
        console.log("WETH balance:", IERC20(WETH).balanceOf(deployer));
        console.log("USDC balance:", IERC20(USDC).balanceOf(deployer));

        vm.startBroadcast(pk);

        AzothConfig config;
        AzothHub hub;
        bytes32 poolId = keccak256(abi.encodePacked(UNI_POOL));
        AzothALM alm;
        AzothCDP cdp;
        AzothVault vault;

        {
            // 1. Deploy AzothConfig (proxy)
            AzothConfig configImpl = new AzothConfig();
            config = AzothConfig(address(new ERC1967Proxy(address(configImpl), abi.encodeCall(AzothConfig.initialize, (deployer)))));
            console.log("AzothConfig:", address(config));

            // 2. Deploy AzothHub (proxy)
            AzothHub hubImpl = new AzothHub();
            hub = AzothHub(address(new ERC1967Proxy(address(hubImpl), abi.encodeCall(AzothHub.initialize, (address(config))))));
            console.log("AzothHub:", address(hub));
        }

        {
            // 3. Pre-compute ALM & CDP proxy addresses
            // nonce+0: registerPool tx, nonce+1: ALM impl, nonce+2: ALM proxy,
            // nonce+3: CDP impl, nonce+4: CDP proxy
            uint64 nonce = vm.getNonce(deployer);
            address predictedAlm = vm.computeCreateAddress(deployer, nonce + 2);
            address predictedCdp = vm.computeCreateAddress(deployer, nonce + 4);

            // 4. Register pool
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
                    feedVolatile: FEED_ETH,
                    feedStable: FEED_USDC,
                    wideRangeTicks: WIDE_RANGE,
                    baseRangeTicks: BASE_RANGE,
                    limitRangeTicks: LIMIT_RANGE,
                    wideWeightBps: WIDE_WEIGHT
                })
            );

            // 5. Deploy AzothALM (proxy)
            AzothALM almImpl = new AzothALM();
            alm = AzothALM(
                address(new ERC1967Proxy(address(almImpl), abi.encodeCall(AzothALM.initialize, (address(config), poolId, "Azoth ALM WETH/USDC", "azALM"))))
            );
            require(address(alm) == predictedAlm, "ALM address mismatch");
            console.log("AzothALM:", address(alm));

            // 6. Deploy AzothCDP (proxy)
            AzothCDP cdpImpl = new AzothCDP();
            cdp = AzothCDP(
                address(new ERC1967Proxy(address(cdpImpl), abi.encodeCall(AzothCDP.initialize, (address(config), poolId, USDC, "Azoth CDP USDC", "azCDP"))))
            );
            require(address(cdp) == predictedCdp, "CDP address mismatch");
            console.log("AzothCDP:", address(cdp));

            // 7. Deploy AzothVault (proxy)
            AzothVault vaultImpl = new AzothVault();
            vault = AzothVault(
                address(
                    new ERC1967Proxy(address(vaultImpl), abi.encodeCall(AzothVault.initialize, (address(config), poolId, "Azoth Vault WETH/USDC", "azVault")))
                )
            );
            console.log("AzothVault:", address(vault));

            // Set vault in config
            config.setPoolVault(poolId, address(vault));
        }

        {
            // 8. Deploy viewers
            EngineViewer engineViewer = new EngineViewer(address(alm), UNI_POOL, address(config), poolId);
            LendingViewer lendingViewer = new LendingViewer(address(cdp), address(config), poolId);
            HubViewer hubViewer = new HubViewer(address(hub), address(config));
            AzothLens lens = new AzothLens(address(config), address(hubViewer));

            console.log("EngineViewer:", address(engineViewer));
            console.log("LendingViewer:", address(lendingViewer));
            console.log("HubViewer:", address(hubViewer));
            console.log("AzothLens:", address(lens));

            // Set viewers in config (needed by Lens)
            config.setPoolViewers(poolId, address(engineViewer), address(lendingViewer));
        }

        // 9. Configure registry — deployer sets up, then transfers to OWNER
        config.setHub(address(hub));
        config.setTreasury(deployer); // deployer as treasury first so vault.setSwapRouter works
        config.setKeeper(OWNER, true);
        config.setSwapRouter(SWAP_ROUTER, true);
        vault.setSwapRouter(SWAP_ROUTER);
        config.setTreasury(OWNER); // now transfer treasury to permanent OWNER

        // 10. Seed CDP with USDC (shares burnt)
        IERC20(USDC).approve(address(cdp), SEED_USDC);
        cdp.deposit(SEED_USDC, address(0xdead));
        console.log("Burn Seeded Shares");

        // 11. Seed vault position (must be called by deployer, position under deployer)
        IERC20(WETH).approve(address(hub), SEED_WETH);
        hub.open(poolId, SEED_WETH, 0);
        console.log("Deposited WETH via Hub (deployer seeds initial position)");

        // 12. Transfer admin roles from deployer to OWNER
        if (deployer != OWNER) {
            bytes32 adminRole = config.ADMIN_ROLE();
            bytes32 defaultAdmin = config.DEFAULT_ADMIN_ROLE();

            // Grant OWNER roles on Config
            config.grantRole(adminRole, OWNER);
            config.grantRole(defaultAdmin, OWNER);
            // Grant OWNER roles on Hub
            hub.grantRole(hub.ADMIN_ROLE(), OWNER);
            hub.grantRole(hub.DEFAULT_ADMIN_ROLE(), OWNER);

            // Revoke deployer roles
            config.revokeRole(adminRole, deployer);
            hub.revokeRole(hub.ADMIN_ROLE(), deployer);
            config.renounceRole(defaultAdmin, deployer);
            hub.renounceRole(hub.DEFAULT_ADMIN_ROLE(), deployer);

            console.log("Admin roles transferred to OWNER");
        }

        vm.stopBroadcast();

        console.log("");
        console.log("=== Deployment Complete ===");
        console.log("OWNER:", OWNER);
        console.log("Pool ID:", vm.toString(poolId));
    }
}

// source .env && forge script script/Deploy.s.sol:Deploy --rpc-url $ARB_RPC_URL --private-key $PRIVATE_KEY -vv
// source .env && forge script script/Deploy.s.sol:Deploy --rpc-url $ARB_RPC_URL --private-key $PRIVATE_KEY --broadcast --slow --verify --etherscan-api-key $ARBISCAN_API_KEY -vv
