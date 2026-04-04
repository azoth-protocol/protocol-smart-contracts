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
import { IAzothVault } from "../../interfaces/IAzothVault.sol";
import { AzothVaultLib } from "./libs/AzothVaultLib.sol";

contract AzothVault is Initializable, ERC4626Upgradeable, ReentrancyGuardUpgradeable, UUPSUpgradeable, PausableUpgradeable, IAzothVault {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error NotAdmin();
    error NotHub();
    error DirectDepositDisabled();

    // ─── Storage ────────────────────────────────────────────────
    IAzothConfig public config;
    bytes32 public override poolId;

    IAzothALM public engine;
    IAzothCDP public cdp;
    IERC20 public volatile;
    IERC20 public stable;
    uint8 public decimalsVolatile;
    uint8 public decimalsStable;

    uint256 public override totalCollateralALM;
    uint256 public override totalDebtStable;
    uint256 public totalDepositedVolatile;
    uint256 public seedLock;
    address public swapRouter;

    uint256[25] private __gap;

    // ─── VaultState Slot ────────────────────────────────────────
    bytes32 private constant VAULT_STATE_SLOT = keccak256("azoth.vault.state");

    /// @notice Returns the storage pointer to the VaultState struct at a fixed slot
    function _vaultState() private pure returns (AzothVaultLib.VaultState storage vs) {
        bytes32 slot = VAULT_STATE_SLOT;
        assembly {
            vs.slot := slot
        }
    }

    /// @notice Copies main contract storage into the VaultState struct for library calls
    function _syncToLib() private {
        AzothVaultLib.VaultState storage vs = _vaultState();
        vs.config = config;
        vs.poolId = poolId;
        vs.engine = engine;
        vs.cdp = cdp;
        vs.volatile = volatile;
        vs.stable = stable;
        vs.decimalsVolatile = decimalsVolatile;
        vs.decimalsStable = decimalsStable;
        vs.totalCollateralALM = totalCollateralALM;
        vs.totalDebtStable = totalDebtStable;
        vs.totalDepositedVolatile = totalDepositedVolatile;
        vs.seedLock = seedLock;
        vs.swapRouter = swapRouter;
    }

    /// @notice Copies mutable totals back from VaultState struct into contract storage
    function _syncFromLib() private {
        AzothVaultLib.VaultState storage vs = _vaultState();
        totalCollateralALM = vs.totalCollateralALM;
        totalDebtStable = vs.totalDebtStable;
        totalDepositedVolatile = vs.totalDepositedVolatile;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the vault with config, pool reference, and ERC4626 metadata
    function initialize(address _config, bytes32 _poolId, string calldata _name, string calldata _symbol) external initializer {
        IAzothConfig.PoolEntry memory p = IAzothConfig(_config).getPool(_poolId);

        __ERC4626_init(IERC20(p.volatile));
        __ERC20_init(_name, _symbol);
        __Pausable_init();
        __ReentrancyGuard_init();

        config = IAzothConfig(_config);
        poolId = _poolId;
        engine = IAzothALM(p.engine);
        cdp = IAzothCDP(p.lending);
        volatile = IERC20(p.volatile);
        stable = IERC20(p.stable);
        decimalsVolatile = p.decimalsVolatile;
        decimalsStable = p.decimalsStable;
        seedLock = p.decimalsVolatile > 6 ? 10 ** (p.decimalsVolatile - 6) : 1;
    }

    /// @notice Restricts UUPS upgrades to the treasury admin
    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != config.treasury()) revert NotAdmin();
    }

    // ─── Modifiers ──────────────────────────────────────────────

    modifier onlyHub() {
        if (msg.sender != config.hub()) revert NotHub();
        _;
    }

    // ─── ERC4626 Overrides ──────────────────────────────────────

    /// @notice Returns the vault's net asset value denominated in the volatile token
    function totalAssets() public view override(ERC4626Upgradeable, IAzothVault) returns (uint256) {
        return AzothVaultLib.computeTotalAssets(_vaultState(), totalSupply());
    }

    /// @notice Blocks direct ERC4626 deposits — use depositFor via the Hub instead
    function _deposit(address, address, uint256, uint256) internal pure override {
        revert DirectDepositDisabled();
    }

    /// @notice Blocks direct ERC4626 withdrawals — use withdrawFor via the Hub instead
    function _withdraw(address, address, address, uint256, uint256) internal pure override {
        revert DirectDepositDisabled();
    }

    // ─── Hub-Only Operations ────────────────────────────────────

    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice Deposits volatile tokens for a user — borrows stable, adds LP, and mints vault shares
    function depositFor(address user, uint256 volatileAmount, uint256 minShares)
        external
        override
        onlyHub
        nonReentrant
        whenNotPaused
        returns (uint256 sharesMinted)
    {
        _syncToLib();
        AzothVaultLib.VaultState storage vs = _vaultState();

        AzothVaultLib.checkTwapGuard(vs);

        uint256 supply = totalSupply();
        uint256 assetsBefore = totalAssets();

        (uint256 almMinted, uint256 borrowStable, uint256 shares) = AzothVaultLib.deposit(vs, user, volatileAmount, supply, assetsBefore);

        _syncFromLib();

        // Mint vault shares
        if (supply == 0) {
            sharesMinted = shares;
            _mint(DEAD, seedLock);
            _mint(user, sharesMinted);
        } else {
            sharesMinted = shares;
            _mint(user, sharesMinted);
        }

        if (sharesMinted < minShares) revert AzothVaultLib.SlippageShares();

        emit VaultDeposit(user, volatileAmount, borrowStable, almMinted, sharesMinted);
    }

    /// @notice Burns vault shares, removes LP, repays debt, and returns volatile to the user
    function withdrawFor(address user, uint256 shares, uint256 minVolatileOut) external override onlyHub nonReentrant returns (uint256 volatileOut) {
        if (shares == 0) revert AzothVaultLib.ZeroAmount();
        if (balanceOf(user) < shares) revert AzothVaultLib.InsufficientShares();

        _syncToLib();
        AzothVaultLib.VaultState storage vs = _vaultState();

        AzothVaultLib.checkTwapGuard(vs);

        AzothVaultLib.WithdrawResult memory r = AzothVaultLib.withdraw(vs, shares, totalSupply());

        _syncFromLib();

        _burn(user, shares);

        volatileOut = r.volatileOut;
        if (volatileOut > 0) volatile.safeTransfer(msg.sender, volatileOut);
        if (r.remainingStable > 0) stable.safeTransfer(user, r.remainingStable);

        if (volatileOut < minVolatileOut) revert AzothVaultLib.SlippageVolatile();

        emit VaultWithdraw(user, shares, r.almUnlocked, r.stableForDebt, volatileOut);
    }

    /// @notice Partial withdrawal — burns some shares but requires the user to keep a remaining position
    function reduceFor(address user, uint256 shares, uint256 minVolatileOut) external override onlyHub nonReentrant returns (uint256 volatileOut) {
        if (shares == 0) revert AzothVaultLib.ZeroAmount();
        if (balanceOf(user) < shares) revert AzothVaultLib.InsufficientShares();
        if (shares == balanceOf(user)) revert AzothVaultLib.ZeroAmount();

        _syncToLib();
        AzothVaultLib.VaultState storage vs = _vaultState();

        AzothVaultLib.checkTwapGuard(vs);

        AzothVaultLib.WithdrawResult memory r = AzothVaultLib.withdraw(vs, shares, totalSupply());

        _syncFromLib();

        _burn(user, shares);

        volatileOut = r.volatileOut;
        if (volatileOut > 0) volatile.safeTransfer(msg.sender, volatileOut);
        if (r.remainingStable > 0) stable.safeTransfer(user, r.remainingStable);

        if (volatileOut < minVolatileOut) revert AzothVaultLib.SlippageVolatile();

        emit VaultWithdraw(user, shares, r.almUnlocked, r.stableForDebt, volatileOut);
    }

    /// @notice Adds extra volatile and/or stable to the vault position as additional collateral
    function topUpFor(address, uint256 volatileAmount, uint256 stableAmount) external override onlyHub nonReentrant whenNotPaused returns (uint256 almMinted) {
        _syncToLib();

        AzothVaultLib.TopUpResult memory r = AzothVaultLib.topUp(_vaultState(), volatileAmount, stableAmount);

        _syncFromLib();

        almMinted = r.almMinted;

        if (r.excessA > 0) volatile.safeTransfer(msg.sender, r.excessA);
        if (r.excessB > 0) stable.safeTransfer(msg.sender, r.excessB);
    }

    /// @notice Repays part of the vault's aggregate stable debt
    function payDownFor(address, uint256 stableAmount) external override onlyHub nonReentrant {
        _syncToLib();
        AzothVaultLib.payDown(_vaultState(), stableAmount);
        _syncFromLib();
    }

    /// @notice Seizes ALM collateral by repaying stable debt on behalf of an underwater position
    function liquidateFor(address, address liquidator, uint256 repayAmount) external override onlyHub nonReentrant returns (uint256 almSeized) {
        _syncToLib();

        uint256 actualRepaid;
        (almSeized, actualRepaid) = AzothVaultLib.liquidate(_vaultState(), repayAmount);

        _syncFromLib();

        IERC20(address(engine)).safeTransfer(liquidator, almSeized);

        uint256 excess = stable.balanceOf(address(this));
        if (excess > 0) stable.safeTransfer(liquidator, excess);
    }

    // ─── View Functions ─────────────────────────────────────────

    /// @notice Returns the price of one vault share in WAD (18 decimals)
    function sharePrice() external view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 1e18;
        return totalAssets() * 1e18 / supply;
    }

    /// @notice Estimates shares minted for a given volatile deposit amount
    function previewDeposit(uint256 volatileAmount) public view override(ERC4626Upgradeable, IAzothVault) returns (uint256 shares) {
        uint256 supply = totalSupply();
        if (supply == 0) return volatileAmount > seedLock ? volatileAmount - seedLock : 0;
        uint256 assets = totalAssets();
        if (assets == 0) return volatileAmount;
        return volatileAmount * supply / assets;
    }

    /// @notice Estimates volatile tokens returned for burning a given number of shares
    function previewWithdraw(uint256 shares) public view override(ERC4626Upgradeable, IAzothVault) returns (uint256 volatileOut) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        uint256 assets = totalAssets();
        return assets * shares / supply;
    }

    /// @notice Returns the vault's aggregate health factor (collateral value / debt value)
    function healthFactor() external view override returns (uint256) {
        return AzothVaultLib.computeHealthFactor(_vaultState());
    }

    // ─── Admin ──────────────────────────────────────────────────

    /// @notice Sets the whitelisted swap router used for volatile-to-stable swaps on withdrawal
    function setSwapRouter(address _router) external {
        if (msg.sender != config.treasury()) revert NotAdmin();
        if (!config.swapRouter(_router)) revert AzothVaultLib.NoSwapRouter();
        swapRouter = _router;
    }

    // ─── Pause ──────────────────────────────────────────────────

    /// @notice Pauses deposits — callable by treasury admin or keeper
    function pause() external {
        if (msg.sender != config.treasury() && !config.keeper(msg.sender)) revert NotAdmin();
        _pause();
    }

    /// @notice Unpauses deposits — only callable by treasury admin
    function unpause() external {
        if (msg.sender != config.treasury()) revert NotAdmin();
        _unpause();
    }
}
