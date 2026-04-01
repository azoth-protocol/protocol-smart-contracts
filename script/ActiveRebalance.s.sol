// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { Transmuter } from "../src/alm/Transmuter.sol";
import { ITransmuter } from "../src/interfaces/ITransmuter.sol";

/// @title ActiveRebalance — Trigger an active rebalance via Uniswap SwapRouter02
///
/// Usage:
///   source .env
///
///   # Dry run:
///   forge script script/ActiveRebalance.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY
///
///   # Broadcast:
///   forge script script/ActiveRebalance.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY --broadcast
contract ActiveRebalance is Script {
    // ─── Addresses ───────────────────────────────────────────────
    address constant TRANSMUTER = 0xF923Fb21ecF2073fC47bb057E62Ef4506C0c6D5F;
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45; // Uniswap SwapRouter02
    address constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    uint24 constant POOL_FEE = 500; // 0.05%

    // ─── Swap Config (edit these) ────────────────────────────────
    bool constant IS_ZERO_FOR_ONE = true;        // true = WETH→USDC (swap the residual WETH after deploying wide+base)
    uint256 constant SENT_AMOUNT = 0.001 ether;  // ~full residual WETH after wide+base deployment
    uint256 constant MIN_REBALANCE_OUT = 0;      // set higher in production
    uint256 constant DEADLINE_OFFSET = 600;      // 10 minutes from now

    function run() external {
        uint256 pk = vm.envUint("OWNER_PKEY");
        address owner = vm.addr(pk);

        Transmuter transmuter = Transmuter(TRANSMUTER);

        // Resolve token direction
        address tokenIn = IS_ZERO_FOR_ONE ? WETH : USDC;
        address tokenOut = IS_ZERO_FOR_ONE ? USDC : WETH;

        console.log("Active Rebalance");
        console.log("  Caller:", owner);
        console.log("  Swapping", SENT_AMOUNT, tokenIn == USDC ? "USDC" : "WETH");
        console.log("  Direction:", tokenIn == USDC ? "USDC -> WETH" : "WETH -> USDC");

        // ── Build SwapRouter02 payload ───────────────────────────
        // Inner call: exactInputSingle(params)
        bytes memory innerCall = abi.encodeWithSignature(
            "exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))",
            tokenIn,
            tokenOut,
            POOL_FEE,
            TRANSMUTER, // tokens go back to the Transmuter
            SENT_AMOUNT,
            MIN_REBALANCE_OUT,
            uint160(0) // no price limit
        );

        // Wrap in multicall(deadline, calls[]) for SwapRouter02
        bytes[] memory calls = new bytes[](1);
        calls[0] = innerCall;
        bytes memory payload = abi.encodeWithSignature(
            "multicall(uint256,bytes[])",
            block.timestamp + DEADLINE_OFFSET,
            calls
        );

        // ── Build ExternalRebalanceParams ────────────────────────
        ITransmuter.ExternalRebalanceParams memory params = ITransmuter.ExternalRebalanceParams({
            isZeroForOne: IS_ZERO_FOR_ONE,
            sentAmount: SENT_AMOUNT,
            swapper: SWAP_ROUTER,
            payload: payload,
            minRebalanceOut: MIN_REBALANCE_OUT
        });

        vm.startBroadcast(pk);

        // Whitelist swapper if not already (idempotent)
        transmuter.setAllowedSwapper(SWAP_ROUTER, true);

        // Execute active rebalance
        transmuter.activeRebalance(params);

        vm.stopBroadcast();

        // ── Log results ──────────────────────────────────────────
        (uint256 total0, uint256 total1) = transmuter.getTotalAmounts();
        console.log("Active rebalance complete");
        console.log("  Total WETH:", total0);
        console.log("  Total USDC:", total1);
    }
}
