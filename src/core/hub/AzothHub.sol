// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuardUpgradeable } from "../../utils/ReentrancyGuardUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { AccessControlUpgradeable } from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothHub } from "../../interfaces/IAzothHub.sol";
import { HubActions } from "./libs/HubActions.sol";

contract AzothHub is Initializable, UUPSUpgradeable, ReentrancyGuardUpgradeable, PausableUpgradeable, AccessControlUpgradeable, IAzothHub {
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    IAzothConfig public config;

    mapping(address => mapping(bytes32 => Stake)) internal _stakes;

    mapping(bytes32 => uint256) public override poolTotalDepositsVolatile;
    mapping(bytes32 => uint256) public override poolUserCount;

    uint256[30] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the hub with config address and grants admin roles to deployer
    function initialize(address _config) external initializer {
        __Pausable_init();
        __AccessControl_init();
        __ReentrancyGuard_init();

        config = IAzothConfig(_config);
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
    }

    /// @notice Restricts proxy upgrades to ADMIN_ROLE holders
    function _authorizeUpgrade(address) internal override onlyRole(ADMIN_ROLE) { }

    // ─── Internal: HubState accessor ────────────────────────────────

    /// @notice Returns a storage pointer to the HubState struct at a fixed slot
    function _hubState() private pure returns (HubActions.HubState storage hs) {
        // The HubState struct contains only `config` at the first storage slot
        // of this contract (slot 0 after proxy storage). We point the library
        // struct at the same slot where `config` lives.
        //
        // Layout: Initializable (slot 0-1), UUPS (slot 2), ReentrancyGuard
        // (slot 3), Pausable, AccessControl ... then our `config` at the
        // next available slot.  Rather than computing exact offsets, we use
        // a dedicated fixed slot and sync it.
        bytes32 slot = keccak256("azoth.hub.state");
        assembly {
            hs.slot := slot
        }
    }

    /// @notice Copies the current config reference into the HubState storage slot
    function _syncHubState() private {
        _hubState().config = config;
    }

    // ─── User Operations ───────────────────────────────────────────

    /// @notice Opens a new leveraged position by depositing volatile tokens into a pool
    function open(bytes32 poolId, uint256 volatileAmount, uint256 minALM) external override nonReentrant whenNotPaused {
        _syncHubState();
        HubActions.open(_hubState(), _stakes, poolTotalDepositsVolatile, poolUserCount, poolId, volatileAmount, minALM);
    }

    /// @notice Closes a position entirely, withdrawing all vault shares back to volatile
    function close(bytes32 poolId, uint256 minVolatileOut) external override nonReentrant {
        _syncHubState();
        HubActions.close(_hubState(), _stakes, poolTotalDepositsVolatile, poolUserCount, poolId, minVolatileOut);
    }

    /// @notice Partially reduces a position by removing a portion of vault shares
    function reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut) external override nonReentrant {
        _syncHubState();
        HubActions.reduce(_hubState(), _stakes, poolTotalDepositsVolatile, poolId, almToRemove, minVolatileOut);
    }

    /// @notice Adds volatile and/or stable collateral to an existing position
    function topUp(bytes32 poolId, uint256 amountA, uint256 amountB) external override nonReentrant {
        _syncHubState();
        HubActions.topUp(_hubState(), _stakes, poolId, amountA, amountB);
    }

    /// @notice Repays stable debt on an existing position
    function payDown(bytes32 poolId, uint256 stableAmount) external override nonReentrant {
        _syncHubState();
        HubActions.payDown(_hubState(), _stakes, poolId, stableAmount);
    }

    /// @notice Liquidates an undercollateralized position by repaying its debt and seizing collateral
    function liquidate(bytes32 poolId, address user, uint256 repayAmount) external override nonReentrant {
        _syncHubState();
        HubActions.liquidate(_hubState(), _stakes, poolId, user, repayAmount);
    }

    // ─── Read ──────────────────────────────────────────────────────

    /// @notice Returns the stake details (deposited volatile, vault shares, opened timestamp) for a user in a pool
    function stakes(address user, bytes32 poolId) external view override returns (uint256, uint256, uint48) {
        Stake storage s = _stakes[user][poolId];
        return (s.depositedVolatile, s.vaultShares, s.openedAt);
    }

    // ─── Pause ─────────────────────────────────────────────────────

    /// @notice Pauses all user operations on the hub
    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    /// @notice Unpauses the hub, re-enabling user operations
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }
}
