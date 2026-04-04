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

    bytes32 private constant CDP_STATE_SLOT = keccak256("azoth.cdp.state");

    IAzothConfig public config;
    bytes32 public poolId;
    IAzothALM public engine;
    IERC20 public stableToken;
    uint8 public stableDecimals;

    uint256 public override poolDeposits;
    uint256 public override poolBorrowed;
    uint256 public override poolAvailable;
    uint256 public override earnedFeesStable;
    uint256 public override earnedFeesVolatile;

    mapping(address => LendingCore.DebtEntry) public debts;

    uint256 public override totalCollateralALM;
    uint256 public override totalOwedStable;

    uint256[24] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the CDP vault with config, pool, and stable token references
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

    /// @notice Restrict upgrades to the treasury admin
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

    /// @notice Return total assets backing the vault (available + borrowed + harvested fees + unharvested fees + uncollected V3 fees)
    function totalAssets() public view override(ERC4626Upgradeable, IAzothCDP) returns (uint256) {
        uint256 base = LendingAccounting.computeTotalAssets(poolAvailable, poolBorrowed, earnedFeesStable);
        // Include stable fees allocated to CDP in ALM but not yet harvested
        // Plus CDP's share of uncollected V3 fees (converted to stable via oracle)
        return base + engine.cdpOwedB() + engine.cdpPendingFeesInStable();
    }

    /// @dev Track poolDeposits / poolAvailable on deposit
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        super._deposit(caller, receiver, assets, shares);
        poolDeposits += assets;
        poolAvailable += assets;
    }

    /// @dev Track poolDeposits / poolAvailable on withdraw + distribute proportional volatile fees
    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        _harvestFeesInternal();
        if (poolAvailable + earnedFeesStable < assets) revert InsufficientAvailable();
        uint256 fromAvailable = assets > poolAvailable ? poolAvailable : assets;
        uint256 fromFees = assets - fromAvailable;
        unchecked {
            poolAvailable -= fromAvailable;
            if (fromFees > 0) earnedFeesStable -= fromFees;
            uint256 depositReduction = fromAvailable > poolDeposits ? poolDeposits : fromAvailable;
            poolDeposits -= depositReduction;
        }

        // Distribute proportional volatile fees
        uint256 volShare = totalSupply() > 0 ? earnedFeesVolatile * shares / totalSupply() : 0;
        if (volShare > 0) {
            earnedFeesVolatile -= volShare;
            IAzothConfig.PoolEntry memory p = config.getPool(poolId);
            IERC20(p.volatile).safeTransfer(receiver, volShare);
        }

        super._withdraw(caller, receiver, owner, assets, shares);
    }

    // ─── Internal CDPState Helper ──────────────────────────────────

    /// @dev Returns a storage-packed CDPState struct referencing this contract's
    ///      state variables. Because LendingCore takes CDPState as `storage`,
    ///      we store it at a fixed slot and sync before/after calls.
    ///      For simplicity, we use an inline approach: pack into a transient struct.
    ///      Actually, since library functions need a storage ref, we use a dedicated slot.

    /// @notice Return a storage pointer to the CDPState struct at a fixed slot
    function _cdpState() private pure returns (LendingCore.CDPState storage cs) {
        bytes32 slot = CDP_STATE_SLOT;
        assembly {
            cs.slot := slot
        }
    }

    /// @notice Copy contract state variables into the CDPState struct for library calls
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

    /// @notice Write back CDPState struct values to contract state after library calls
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

    /// @notice Borrow stablecoins against collateral, transferring them to the caller
    function openDebt(address user, uint256 stableAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.openDebt(_cdpState(), debts, user, stableAmount);
        _syncStateFromLib();
    }

    /// @notice Lock ALM tokens as collateral for a user's debt position
    function lockCollateral(address user, uint256 almAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.lockCollateral(_cdpState(), debts, user, almAmount);
        _syncStateFromLib();
    }

    /// @notice Repay a user's outstanding stable debt
    function settleDebt(address user, uint256 stableAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.settleDebt(_cdpState(), debts, user, stableAmount);
        _syncStateFromLib();
    }

    /// @notice Release ALM collateral back to the caller if the position remains healthy
    function unlockCollateral(address user, uint256 almAmount) external override onlyHubOrVault nonReentrant whenNotPaused {
        _syncStateToLib();
        LendingCore.unlockCollateral(_cdpState(), debts, user, almAmount);
        _syncStateFromLib();
    }

    /// @notice Deposit token pair into ALM and add the minted ALM as collateral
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

    /// @notice Liquidate an undercollateralized position, seizing ALM collateral
    function seize(address user, uint256 repayAmount) external override onlyHubOrVault nonReentrant whenNotPaused returns (uint256 almTaken) {
        _syncStateToLib();
        almTaken = LendingCore.seize(_cdpState(), debts, user, repayAmount);
        _syncStateFromLib();
    }

    // ─── Fee Collection ────────────────────────────────────────────

    /// @dev Drain accrued CDP fees from the ALM engine into earned buckets
    function _harvestFeesInternal() private {
        (uint256 feeA, uint256 feeB) = engine.drainCdpFees();
        if (feeA > 0 || feeB > 0) {
            earnedFeesStable += feeB;
            earnedFeesVolatile += feeA;
            emit FeesHarvested(feeA, feeB, feeB);
        }
    }

    /// @notice Collect accrued CDP fees from the ALM engine
    function harvestFees() external override onlyKeeper nonReentrant {
        _harvestFeesInternal();
    }

    // ─── Pause ─────────────────────────────────────────────────────

    /// @notice Pause all borrowing and collateral operations (guardian only)
    function pause() external override onlyGuardian {
        _pause();
    }

    /// @notice Resume operations after a pause (admin only)
    function unpause() external override onlyAdmin {
        _unpause();
    }
}
