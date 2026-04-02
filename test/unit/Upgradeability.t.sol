// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "../AzothTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

contract AzothConfigV2 is AzothConfig {
    uint256 public newVariable;

    function setNewVariable(uint256 v) external {
        newVariable = v;
    }
}

contract AzothALMV2 is AzothALM {
    uint256 public newVariable;
}

contract UpgradeabilityTest is AzothTestBase {
    // ─── Config upgrade preserves state ────────────────────────────
    function test_upgrade_config_preservesState() public {
        uint16 feeBefore = config.cdpFeeShareBps();
        uint16 protoFeeBefore = config.protocolFeeShareBps();

        vm.prank(deployer);
        AzothConfigV2 v2Impl = new AzothConfigV2();

        vm.prank(deployer);
        config.upgradeToAndCall(address(v2Impl), "");

        assertEq(config.cdpFeeShareBps(), feeBefore, "cdpFeeShareBps changed");
        assertEq(config.protocolFeeShareBps(), protoFeeBefore, "protocolFeeShareBps changed");

        // New function works
        vm.prank(deployer);
        AzothConfigV2(address(config)).setNewVariable(42);
        assertEq(AzothConfigV2(address(config)).newVariable(), 42);
    }

    // ─── Only UPGRADER_ROLE can upgrade config ─────────────────────
    function test_upgrade_config_onlyUpgraderRole() public {
        AzothConfigV2 v2Impl = new AzothConfigV2();

        vm.prank(alice);
        vm.expectRevert();
        config.upgradeToAndCall(address(v2Impl), "");
    }

    // ─── Cannot re-initialize config ───────────────────────────────
    function test_upgrade_cannotReinitialize() public {
        vm.expectRevert();
        config.initialize(alice);
    }

    // ─── ALM upgrade preserves state ───────────────────────────────
    function test_upgrade_alm_preservesState() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        uint256 supplyBefore = IERC20(address(alm)).totalSupply();
        assertTrue(supplyBefore > 0, "supply should be > 0");

        vm.prank(deployer);
        AzothALMV2 v2Impl = new AzothALMV2();

        vm.prank(deployer);
        alm.upgradeToAndCall(address(v2Impl), "");

        assertEq(IERC20(address(alm)).totalSupply(), supplyBefore, "ALM supply changed after upgrade");
    }

    // ─── Hub upgrade preserves state ───────────────────────────────
    function test_upgrade_hub_preservesState() public {
        _supplyUsdc(carol, 200_000e6);
        _openPosition(alice, 1 ether);

        (uint256 dep,,,) = hub.stakes(alice, poolId);
        assertTrue(dep > 0, "deposit should be > 0");

        vm.prank(deployer);
        AzothHub v2Impl = new AzothHub();

        vm.prank(deployer);
        hub.upgradeToAndCall(address(v2Impl), "");

        (uint256 depAfter,,,) = hub.stakes(alice, poolId);
        assertEq(depAfter, dep, "hub stake changed after upgrade");
    }

    // ─── CDP upgrade preserves state ───────────────────────────────
    function test_upgrade_cdp_preservesState() public {
        _supplyUsdc(carol, 200_000e6);
        uint256 depositsBefore = cdp.poolDeposits();

        vm.prank(deployer);
        AzothCDP v2Impl = new AzothCDP();

        vm.prank(deployer);
        cdp.upgradeToAndCall(address(v2Impl), "");

        assertEq(cdp.poolDeposits(), depositsBefore, "CDP deposits changed after upgrade");
    }

    // ─── New variable in gap works after upgrade ───────────────────
    function test_upgrade_newVariableInGap() public {
        vm.prank(deployer);
        AzothConfigV2 v2 = new AzothConfigV2();

        vm.prank(deployer);
        config.upgradeToAndCall(address(v2), "");

        vm.prank(deployer);
        AzothConfigV2(address(config)).setNewVariable(123);
        assertEq(AzothConfigV2(address(config)).newVariable(), 123);
    }
}
