// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import "forge-std/Script.sol";
import { Transmuter } from "../src/alm/Transmuter.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

/// @title UpgradeTransmuterV4 — Includes unclaimed LP fees in getTotalAmounts()
/// @notice This upgrade modifies `_getTotalAmounts()` to compute and include pending
///         Uniswap V3 trading fees that have accrued since the last rebalance. Previously
///         these fees were invisible until the next burn/collect cycle.
///
///         STORAGE: No new storage variables. The change is purely in the view logic
///         (TransmuterLib gains `computeUnclaimedFees` + `_computeFeesEarned`, and
///         Transmuter's `_getTotalAmounts` reads all 5 position fields instead of 1).
///         No reinitializer is needed.
///
///         IMPACT: After upgrade, `getTotalAmounts()`, `collateralValueOf()`,
///         `totalAssets()`, and `previewRedeem()` will all reflect real-time fee
///         accrual — vault share prices become continuous instead of step-function.
///
///   DRY RUN (no broadcast):
///     forge script script/UpgradeTransmuterV4.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY
///
///   LIVE DEPLOY:
///     forge script script/UpgradeTransmuterV4.s.sol --rpc-url $ARB_RPC_URL --private-key $OWNER_PKEY \
///         --broadcast --verify --etherscan-api-key $ARBISCAN_API_KEY
contract UpgradeTransmuterV4 is Script {
    address constant TRANSMUTER_PROXY = 0x4f43929ADCE128bF8889B807C022a8F5eEe7D356;

    function run() external {
        vm.startBroadcast(vm.envUint("OWNER_PKEY"));

        // 1. Deploy new implementation
        Transmuter newImpl = new Transmuter();
        console.log("New Transmuter implementation:", address(newImpl));

        // 2. Log state before upgrade for verification
        Transmuter proxy = Transmuter(TRANSMUTER_PROXY);
        (uint256 total0Before, uint256 total1Before) = proxy.getTotalAmounts();
        uint256 supplyBefore = proxy.totalSupply();
        console.log("Pre-upgrade totalSupply:", supplyBefore);
        console.log("Pre-upgrade total0:", total0Before);
        console.log("Pre-upgrade total1:", total1Before);

        // 3. Upgrade (no reinitializer needed — pure view logic change)
        UUPSUpgradeable(TRANSMUTER_PROXY).upgradeToAndCall(address(newImpl), "");

        // 4. Verify state is intact
        (uint256 total0After, uint256 total1After) = proxy.getTotalAmounts();
        uint256 supplyAfter = proxy.totalSupply();
        console.log("Post-upgrade totalSupply:", supplyAfter);
        console.log("Post-upgrade total0:", total0After);
        console.log("Post-upgrade total1:", total1After);

        require(supplyAfter == supplyBefore, "Supply changed!");
        // total0/total1 may be >= before (now includes unclaimed fees)
        require(total0After >= total0Before || total1After >= total1Before, "Totals should not decrease");

        console.log("Transmuter V4 upgrade complete - unclaimed fees now included in getTotalAmounts()");

        vm.stopBroadcast();
    }
}
