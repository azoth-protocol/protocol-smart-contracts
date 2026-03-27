// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { Transmuter } from "../src/alm/Transmuter.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title UpgradeTransmuter — Deploy new impl, upgrade proxy, and set asymmetric thresholds atomically.
/// @notice Usage:
///   forge script script/UpgradeTransmuter.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
///       --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
contract UpgradeTransmuter is Script {
    address constant TRANSMUTER_PROXY = 0x4f43929ADCE128bF8889B807C022a8F5eEe7D356;

    // Asymmetric thresholds
    int24 constant BASE_LOWER = 2230; // ~-20%
    int24 constant BASE_UPPER = 4050; // ~+50%
    int24 constant WIDE_LOWER = 5310; // ~-70%
    int24 constant WIDE_UPPER = 5310; // ~+70%
    int24 constant LIMIT_LOWER = 1130; // ~-12%
    int24 constant LIMIT_UPPER = 1130; // ~+12%

    function run() external {
        vm.startBroadcast(vm.envUint("OWNER_PKEY"));

        Transmuter newImpl = new Transmuter();
        console.log("New Transmuter impl:", address(newImpl));

        // Upgrade + set thresholds in one atomic txn
        bytes memory reinitData = abi.encodeCall(
            Transmuter.reinitializeV2, (BASE_LOWER, BASE_UPPER, WIDE_LOWER, WIDE_UPPER, LIMIT_LOWER, LIMIT_UPPER)
        );
        UUPSUpgradeable(TRANSMUTER_PROXY).upgradeToAndCall(address(newImpl), reinitData);

        console.log("Transmuter upgraded with asymmetric thresholds");

        vm.stopBroadcast();
    }
}
