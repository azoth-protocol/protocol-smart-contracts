// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { AzothLens } from "../src/lens/AzothLens.sol";

/// @title DeployLens — Redeploy AzothLens (stateless, no proxy)
/// @notice Usage:
///   source .env
///
///   # Dry run:
///   forge script script/DeployLens.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY
///
///   # Broadcast + verify:
///   forge script script/DeployLens.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
///       --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
contract DeployLens is Script {
    address constant QUINTESSENCE = 0xF394bF4e4671Faf9b385e0D94eD7B6D112325FdC;

    function run() external {
        vm.startBroadcast(vm.envUint("OWNER_PKEY"));

        AzothLens lens = new AzothLens(QUINTESSENCE);
        console.log("New AzothLens deployed:", address(lens));

        vm.stopBroadcast();
    }
}
