// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { Transmuter } from "../src/alm/Transmuter.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title UpgradeTransmuterV3 — Adds totalFeesCollected0/1 tracking
/// @notice No reinitializer needed — new uint256 fields default to 0.
///         Fee tracking begins from the moment of upgrade.
///
///   forge script script/UpgradeTransmuterV3.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
///       --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
contract UpgradeTransmuterV3 is Script {
    address constant TRANSMUTER_PROXY = 0x4f43929ADCE128bF8889B807C022a8F5eEe7D356;

    function run() external {
        vm.startBroadcast(vm.envUint("OWNER_PKEY"));

        Transmuter newImpl = new Transmuter();
        console.log("New Transmuter impl:", address(newImpl));

        UUPSUpgradeable(TRANSMUTER_PROXY).upgradeToAndCall(address(newImpl), "");
        console.log("Transmuter upgraded - fee tracking enabled");

        vm.stopBroadcast();
    }
}
