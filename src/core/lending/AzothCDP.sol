// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { ReentrancyGuardUpgradeable } from "../../utils/ReentrancyGuardUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../interfaces/IAzothCDP.sol";
import { LendingCore } from "./libs/LendingCore.sol";
import { LendingAccounting } from "./libs/LendingAccounting.sol";

contract AzothCDP is Initializable, ERC4626Upgradeable, ReentrancyGuardUpgradeable, UUPSUpgradeable, PausableUpgradeable, IAzothCDP {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error NotAdmin();
    error NotHub();
    error NotKeeper();
    error NotGuardian();
    error InsufficientAvailable();

    // ─── Storage ─────────────────────────────────────────────────────
    IAzothConfig public config;
    bytes32 public poolId;
    IAzothALM public engine;
    IERC20 public stableToken;
    uint8 public stableDecimals;

    uint256 public override poolDeposits;
    uint256 public override poolBorrowed;
    uint256 public override poolAvailable;
    uint256 public override earnedFeesStable;

    mapping(address => LendingCore.DebtEntry) public debts;

    uint256 public override totalCollateralALM;
    uint256 public override totalOwedStable;

    uint256[25] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _config, bytes32 _poolId, address _stableToken, string calldata _name, string calldata _symbol) external initializer {
        __ERC4626_init(IERC20(_stableToken));
        __ERC20_init(_name, _symbol);
        __Pausable_init();
        __ReentrancyGuard_init();

        config = IAzothConfig(_config);
        poolId = _poolId;
        stableToken = IERC20(_stableToken);

        IAzothConfig.PoolEntry memory p = config.getPool(_poolId);
        stableDecimals = p.decimalsStable;
        engine = IAzothALM(p.engine);
    }

    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != config.treasury()) revert NotAdmin();
    }

    // ─── Modifiers ─────────────────────────────────────────────────

    modifier onlyHubOrVault() {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        if (msg.sender != config.hub() && msg.sender != p.vault) revert NotHub();
        _;
    }

    modifier onlyKeeper() {
        if (!config.keeper(msg.sender)) revert NotKeeper();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != config.treasury()) revert NotGuardian();
        _;
    }

    modifier onlyAdmin() {
        if (msg.sender != config.hub() && msg.sender != config.treasury()) revert NotAdmin();
        _;
    }

    // ─── ERC4626 Overrides ─────────────────────────────────────────

    function totalAssets() public view override(ERC4626Upgradeable, IAzothCDP) returns (uint256) {
        return LendingAccounting.computeTotalAssets(poolAvailable, poolBorrowed, earnedFeesStable);
    }

    /// @dev Track poolDeposits / poolAvailable on deposit
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        super._deposit(caller, receiver, assets, shares);
        poolDeposits += assets;
        poolAvailable += assets;
    }

    /// @dev Track poolDeposits / poolAvailable on withdraw
    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        if (poolAvailable < assets) revert InsufficientAvailable();
        uint256 depositReduction = assets > poolDeposits ? poolDeposits : assets;
        unchecked {
            poolDeposits -= depositReduction;
            if (assets > depositReduction) earnedFeesStable -= (assets - depositReduction);
            poolAvailable -= assets; // safe: checked poolAvailable >= assets above
        }
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    // ─── Internal CDPState Helper ──────────────────────────────────

    /// @dev Returns a storage-packed CDPState struct referencing this contract's
    ///      state variables. Because LendingCore takes CDPState as `storage`,
    ///      we store it at a fixed slot and sync before/after calls.
    ///      For simplicity, we use an inline approach: pack into a transient struct.
    ///      Actually, since library functions need a storage ref, we use a dedicated slot.

    bytes32 private constant CDP_STATE_SLOT = keccak256("azoth.cdp.state");

    function _cdpState() private pure returns (LendingCore.CDPState storage cs) {
        bytes32 slot = CDP_STATE_SLOT;
        assembly {
            cs.slot := slot
        }
    }

    function _syncStateToLib() private {
        LendingCore.CDPState storage cs = _cdpState();
        cs.config = config;
        cs.poolId = poolId;
        cs.engine = engine;
        cs.stableToken = stableToken;
        cs.stableDecimals = stableDecimals;
        cs.poolDeposits = poolDeposits;
        cs.poolBorrowed = poolBorrowed;
        cs.poolAvailable = poolAvailable;
        cs.earnedFeesStable = earnedFeesStable;
        cs.totalCollateralALM = totalCollateralALM;
        cs.totalOwedStable = totalOwedStable;
    }

    function _syncStateFromLib() private {
        LendingCore.CDPState storage cs = _cdpState();
        poolDeposits = cs.poolDeposits;
        poolBorrowed = cs.poolBorrowed;
        poolAvailable = cs.poolAvailable;
        earnedFeesStable = cs.earnedFeesStable;
        totalCollateralALM = cs.totalCollateralALM;
        totalOwedStable = cs.totalOwedStable;
    }

    // We also need a debts mapping at the same slot the library expects.
    // Since the library takes `mapping(address => DebtEntry) storage`,
    // we pass `debts` directly. But for CDPState we need the sync approach.

    // ─── Hub-only Interface ────────────────────────────────────────

    function openDebt(address user, uint256 stableAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.openDebt(_cdpState(), debts, user, stableAmount);
        _syncStateFromLib();
    }

    function lockCollateral(address user, uint256 almAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.lockCollateral(_cdpState(), debts, user, almAmount);
        _syncStateFromLib();
    }

    function settleDebt(address user, uint256 stableAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.settleDebt(_cdpState(), debts, user, stableAmount);
        _syncStateFromLib();
    }

    function unlockCollateral(address user, uint256 almAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.unlockCollateral(_cdpState(), debts, user, almAmount);
        _syncStateFromLib();
    }

    function boostCollateral(address user, uint256 amtA, uint256 amtB)
        external
        override
        onlyHubOrVault
        nonReentrant
        whenNotPaused
        returns (uint256 almMinted)
    {
        _syncStateToLib();
        almMinted = LendingCore.boostCollateral(_cdpState(), debts, user, amtA, amtB);
        _syncStateFromLib();
    }

    // ─── Liquidation ───────────────────────────────────────────────

    function seize(address user, uint256 repayAmount) external override onlyHubOrVault nonReentrant whenNotPaused returns (uint256 almTaken) {
        _syncStateToLib();
        almTaken = LendingCore.seize(_cdpState(), debts, user, repayAmount);
        _syncStateFromLib();
    }

    // ─── Fee Collection ────────────────────────────────────────────

    function harvestFees() external override onlyKeeper nonReentrant {
        (uint256 feeA, uint256 feeB) = engine.drainCdpFees();

        earnedFeesStable += feeB;

        // Send volatile fees to treasury — cannot be accounted in stable-only pool
        if (feeA > 0) {
            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            IERC20(p.volatile).safeTransfer(config.treasury(), feeA);
        }

        emit FeesHarvested(feeA, feeB, feeB);
    }

    // ─── Pause ─────────────────────────────────────────────────────

    function pause() external override onlyGuardian {
        _pause();
    }

    function unpause() external override onlyAdmin {
        _unpause();
    }
}
