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

    function initialize(address _config) external initializer {
        __Pausable_init();
        __AccessControl_init();
        __ReentrancyGuard_init();

        config = IAzothConfig(_config);
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);
    }

    function _authorizeUpgrade(address) internal override onlyRole(ADMIN_ROLE) { }

    // ─── Internal: HubState accessor ────────────────────────────────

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

    function _syncHubState() private {
        _hubState().config = config;
    }

    // ─── User Operations ───────────────────────────────────────────

    function open(bytes32 poolId, uint256 volatileAmount, uint256 minALM) external override nonReentrant whenNotPaused {
        _syncHubState();
        HubActions.open(_hubState(), _stakes, poolTotalDepositsVolatile, poolUserCount, poolId, volatileAmount, minALM);
    }

    function close(bytes32 poolId, uint256 minVolatileOut) external override nonReentrant {
        _syncHubState();
        HubActions.close(_hubState(), _stakes, poolTotalDepositsVolatile, poolUserCount, poolId, minVolatileOut);
    }

    function reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut) external override nonReentrant {
        _syncHubState();
        HubActions.reduce(_hubState(), _stakes, poolTotalDepositsVolatile, poolId, almToRemove, minVolatileOut);
    }

    function topUp(bytes32 poolId, uint256 amountA, uint256 amountB) external override nonReentrant {
        _syncHubState();
        HubActions.topUp(_hubState(), _stakes, poolId, amountA, amountB);
    }

    function payDown(bytes32 poolId, uint256 stableAmount) external override nonReentrant {
        _syncHubState();
        HubActions.payDown(_hubState(), _stakes, poolId, stableAmount);
    }

    function liquidate(bytes32 poolId, address user, uint256 repayAmount) external override nonReentrant {
        _syncHubState();
        HubActions.liquidate(_hubState(), _stakes, poolId, user, repayAmount);
    }

    // ─── Read ──────────────────────────────────────────────────────

    function stakes(address user, bytes32 poolId) external view override returns (uint256, uint256, uint256, uint48) {
        Stake storage s = _stakes[user][poolId];
        return (s.depositedVolatile, s.almHeld, s.stableDebt, s.openedAt);
    }

    // ─── Pause ─────────────────────────────────────────────────────

    function pause() external onlyRole(ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }
}
