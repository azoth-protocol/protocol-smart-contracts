// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Pythia } from "../src/oracle/Pythia.sol";
import { Transmuter } from "../src/alm/Transmuter.sol";
import { Arcanum } from "../src/cdp/Arcanum.sol";
import { Athanor } from "../src/vault/Athanor.sol";
import { Quintessence } from "../src/router/Quintessence.sol";
import { AzothLens } from "../src/lens/AzothLens.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Deploy — Full Azoth protocol deployment on Arbitrum One
/// @notice Deploys all 5 contracts behind UUPS proxies for the WETH/USDC 0.05% pool.
///
/// Usage:
///   source .env
///
///   # Dry run (simulation):
///   forge script script/Deploy.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY
///
///   # Broadcast + verify:
///   forge script script/Deploy.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
///       --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
contract Deploy is Script {
    // ─── Arbitrum Mainnet Addresses ────────────────────────────
    address constant POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0; // WETH/USDC 0.05%
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address constant ETH_USD_FEED = 0xe4dF63Bf89fD868A899F2422B030709FD79Be921; // Chainlink SVR
    address constant USDC_USD_FEED = 0xe4c892BE702F8e0771122CCaAA0E50BF9639e2Fd; // Chainlink SVR
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45; // Uniswap SwapRouter02

    // ─── Transmuter (ALM) Config ──────────────────────────────
    int24 constant BASE_LOWER_THRESHOLD = 4310; // -35% below current tick
    int24 constant BASE_UPPER_THRESHOLD = 3000; // +35% above current tick
    int24 constant WIDE_LOWER_THRESHOLD = 6930; // -50% below current tick
    int24 constant WIDE_UPPER_THRESHOLD = 4050; // +50% above current tick
    int24 constant LIMIT_LOWER_THRESHOLD = 1130; // ~12% below current tick
    int24 constant LIMIT_UPPER_THRESHOLD = 1130; // ~12% above current tick
    uint24 constant WIDE_RANGE_WEIGHT = 100_000; // 10% of liquidity to wide range
    uint24 constant CDP_FEE_SHARE = 100_000; // 10% of USDC fees → CDP suppliers
    uint32 constant REBALANCE_PERIOD = 3600; // 1 hour minimum between rebalances
    int24 constant MAX_TWAP_DEVIATION = 50; // 0.5% max spot-vs-TWAP deviation
    uint32 constant TWAP_DURATION = 60; // 1 minute TWAP lookback

    // ─── Arcanum (CDP) Config ─────────────────────────────────
    uint256 constant LIQUIDATION_CR = 1.05e18; // 130% minimum CR
    uint8 constant STABLE_DECIMALS = 6; // USDC

    function run() external {
        uint256 deployerPk = vm.envUint("OWNER_PKEY");
        address owner = vm.addr(deployerPk);
        address keeper = owner; // owner acts as keeper initially — update later via setKeeper()

        console.log("Deployer / Owner:", owner);
        console.log("Chain ID:", block.chainid);

        vm.startBroadcast(deployerPk);

        // ═══════════════════════════════════════════════════════
        //  1. PYTHIA (Oracle)
        // ═══════════════════════════════════════════════════════
        Pythia pythiaImpl = new Pythia();
        Pythia pythia = Pythia(address(new ERC1967Proxy(address(pythiaImpl), abi.encodeCall(Pythia.initialize, (owner)))));
        pythia.setOracle(WETH, ETH_USD_FEED, 86400 * 2, 18);
        pythia.setOracle(USDC, USDC_USD_FEED, 86400 * 2, STABLE_DECIMALS);

        console.log("Pythia impl:", address(pythiaImpl));
        console.log("Pythia proxy:", address(pythia));

        // ═══════════════════════════════════════════════════════
        //  2. TRANSMUTER (ALM)
        // ═══════════════════════════════════════════════════════
        Transmuter transmuterImpl = new Transmuter();
        Transmuter transmuter = Transmuter(
            address(
                new ERC1967Proxy(
                    address(transmuterImpl),
                    abi.encodeCall(
                        Transmuter.initialize,
                        (
                            POOL,
                            owner,
                            keeper,
                            BASE_LOWER_THRESHOLD,
                            BASE_UPPER_THRESHOLD,
                            WIDE_LOWER_THRESHOLD,
                            WIDE_UPPER_THRESHOLD,
                            LIMIT_LOWER_THRESHOLD,
                            LIMIT_UPPER_THRESHOLD,
                            WIDE_RANGE_WEIGHT,
                            CDP_FEE_SHARE,
                            REBALANCE_PERIOD,
                            MAX_TWAP_DEVIATION,
                            TWAP_DURATION,
                            type(uint256).max // no supply cap
                        )
                    )
                )
            )
        );

        console.log("Transmuter impl:", address(transmuterImpl));
        console.log("Transmuter proxy:", address(transmuter));

        // ═══════════════════════════════════════════════════════
        //  3. ARCANUM (CDP / Lending Pool)
        // ═══════════════════════════════════════════════════════
        Arcanum arcanumImpl = new Arcanum();
        Arcanum arcanum = Arcanum(
            address(
                new ERC1967Proxy(
                    address(arcanumImpl),
                    abi.encodeCall(Arcanum.initialize, (USDC, address(transmuter), address(pythia), STABLE_DECIMALS, LIQUIDATION_CR, owner))
                )
            )
        );

        console.log("Arcanum impl:", address(arcanumImpl));
        console.log("Arcanum proxy:", address(arcanum));

        // ═══════════════════════════════════════════════════════
        //  4. ATHANOR (ERC-4626 Vault)
        // ═══════════════════════════════════════════════════════
        Athanor athanorImpl = new Athanor();
        Athanor athanor = Athanor(
            address(
                new ERC1967Proxy(
                    address(athanorImpl),
                    abi.encodeCall(
                        Athanor.initialize, (WETH, USDC, address(transmuter), address(arcanum), address(pythia), STABLE_DECIMALS, SWAP_ROUTER, owner)
                    )
                )
            )
        );

        console.log("Athanor impl:", address(athanorImpl));
        console.log("Athanor proxy:", address(athanor));

        // ═══════════════════════════════════════════════════════
        //  5. QUINTESSENCE (Router)
        // ═══════════════════════════════════════════════════════
        Quintessence quintessenceImpl = new Quintessence();
        Quintessence quintessence = Quintessence(address(new ERC1967Proxy(address(quintessenceImpl), abi.encodeCall(Quintessence.initialize, (owner)))));

        console.log("Quintessence impl:", address(quintessenceImpl));
        console.log("Quintessence proxy:", address(quintessence));

        // ═══════════════════════════════════════════════════════
        //  6. WIRE CONTRACTS TOGETHER
        // ═══════════════════════════════════════════════════════

        // Transmuter: authorize vault and set CDP for fee forwarding
        transmuter.setVault(address(athanor));
        transmuter.setCDP(address(arcanum));

        // Arcanum: authorize vault as borrower
        arcanum.setAuthorizedBorrower(address(athanor), true);

        // Router: register the vault as pool 0
        uint256 poolId = quintessence.registerPool(address(athanor));

        console.log("Pool registered with ID:", poolId);

        // ═══════════════════════════════════════════════════════
        //  7. AZOTH LENS (Read-Only Aggregator)
        // ═══════════════════════════════════════════════════════
        AzothLens lens = new AzothLens(address(quintessence));

        console.log("AzothLens:", address(lens));

        // ═══════════════════════════════════════════════════════
        //  8. SEED: Supply 30 USDC to CDP + Deposit 0.007 WETH into Vault
        // ═══════════════════════════════════════════════════════

        // Arcanum needs volatile asset set for dual-fee tracking
        arcanum.setVolatileAsset(WETH);

        // Supply 30 USDC to CDP so the vault can borrow
        uint256 seedSupply = 30e6; // 30 USDC
        IERC20(USDC).approve(address(arcanum), seedSupply);
        arcanum.supply(seedSupply);
        console.log("Seeded CDP with 30 USDC");

        // Deposit 0.007 WETH into the vault
        uint256 seedDeposit = 0.007 ether; // 0.007 WETH
        IERC20(WETH).approve(address(athanor), seedDeposit);
        athanor.deposit(seedDeposit, owner);
        console.log("Deposited 0.007 WETH into vault");

        vm.stopBroadcast();

        // ═══════════════════════════════════════════════════════
        //  DEPLOYMENT SUMMARY
        // ═══════════════════════════════════════════════════════
        console.log("");
        console.log("=== DEPLOYMENT COMPLETE ===");
        console.log("");
        console.log("| Contract       | Proxy                                      | Implementation                             |");
        console.log("|----------------|--------------------------------------------|--------------------------------------------|");
        _logRow("Pythia", address(pythia), address(pythiaImpl));
        _logRow("Transmuter", address(transmuter), address(transmuterImpl));
        _logRow("Arcanum", address(arcanum), address(arcanumImpl));
        _logRow("Athanor", address(athanor), address(athanorImpl));
        _logRow("Quintessence", address(quintessence), address(quintessenceImpl));
        console.log("");
        console.log("AzothLens (no proxy):", address(lens));
        console.log("");
        console.log("Pool: WETH/USDC 0.05% |", POOL);
        console.log("Owner:", owner);
        console.log("Keeper:", keeper);
        console.log("");
        console.log("POST-DEPLOY CHECKLIST:");
        console.log("  1. Fund CDP: call arcanum.supply(amount) with USDC to enable borrowing");
        console.log("  2. Set keeper: call transmuter.setKeeper(keeperAddress) if different from owner");
        console.log("  3. Test deposit: deposit a small amount of WETH via the router");
    }

    function _logRow(string memory name, address proxy, address impl) internal pure {
        console.log(string.concat("| ", _pad(name, 14), " | ", vm.toString(proxy), " | ", vm.toString(impl), " |"));
    }

    function _pad(string memory s, uint256 len) internal pure returns (string memory) {
        bytes memory b = bytes(s);
        if (b.length >= len) return s;
        bytes memory padded = new bytes(len);
        for (uint256 i; i < b.length; i++) {
            padded[i] = b[i];
        }
        for (uint256 i = b.length; i < len; i++) {
            padded[i] = " ";
        }
        return string(padded);
    }
}
