// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IAthanor } from "../interfaces/IAthanor.sol";
import { IPythia } from "../interfaces/IPythia.sol";
import { Transmuter } from "../alm/Transmuter.sol";
import { Arcanum } from "../cdp/Arcanum.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";
import { AthanorLib } from "./AthanorLib.sol";

/// @title Athanor — ERC-4626 Leveraged Yield Vault
/// @notice Accepts single-asset volatile deposits (e.g. WETH), then:
///           1. Borrows matching stablecoins from the CDP pool.
///           2. Deposits both tokens into the ALM for leveraged LP yield.
///           3. Posts the ALM LP shares back to the CDP as collateral.
///         Share math is driven by the net equity (collateral value − debt), so
///         every standard ERC-4626 function (previewDeposit, convertToShares, etc.)
///         automatically accounts for leverage and fee accrual.
/// @dev    Inherits ERC-4626 (UUPS upgradeable). Pure math delegated to AthanorLib.
contract Athanor is IAthanor, ERC4626Upgradeable, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;
    /// @notice Hard cap on slippage for DEX aggregator swaps (10%).
    uint256 constant MAX_SLIPPAGE_BPS = 1000;

    // ═══════════════════════════════════════════════════════════
    //                        STORAGE
    // ═══════════════════════════════════════════════════════════

    /// @notice The stablecoin paired with the volatile asset (e.g. USDC).
    IERC20 public stableAsset;

    /// @notice The Automated Liquidity Manager that manages LP positions.
    Transmuter public alm;

    /// @notice The CDP pool that lends stables against ALM LP collateral.
    Arcanum public cdp;

    /// @notice Price oracle for both the volatile and stable assets.
    IPythia public oracle;

    /// @notice Native decimals of `stableAsset` (e.g. 6 for USDC).
    uint8 public stableDecimals;

    /// @notice Owner-managed whitelist of allowed DEX aggregator routers.
    ///         Only addresses in this map may be passed to `withdrawWithSwap`.
    mapping(address => bool) public allowedSwappers;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the vault.
    /// @param _volatileAsset  ERC-20 token deposited by users (e.g. WETH).
    /// @param _stableAsset    Paired stablecoin (e.g. USDC).
    /// @param _alm            Deployed Transmuter proxy address.
    /// @param _cdp            Deployed Arcanum proxy address.
    /// @param _oracle         Deployed Pythia proxy address.
    /// @param _stableDecimals Native decimals of the stable asset.
    /// @param _owner          Initial contract owner.
    function initialize(address _volatileAsset, address _stableAsset, address _alm, address _cdp, address _oracle, uint8 _stableDecimals, address _owner)
        external
        initializer
    {
        __ERC4626_init(IERC20(_volatileAsset));
        __ERC20_init("Azoth Vault", "azVault");
        __Ownable_init(_owner);
        stableAsset = IERC20(_stableAsset);
        alm = Transmuter(_alm);
        cdp = Arcanum(_cdp);
        oracle = IPythia(_oracle);
        stableDecimals = _stableDecimals;
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                    SWAPPER WHITELIST
    // ═══════════════════════════════════════════════════════════

    /// @notice Add or remove a DEX aggregator address from the swapper whitelist.
    ///         Only whitelisted addresses may be supplied to `withdrawWithSwap`.
    /// @param swapper  DEX aggregator router address.
    /// @param allowed  True to whitelist, false to remove.
    function setAllowedSwapper(address swapper, bool allowed) external onlyOwner {
        if (swapper == address(0)) revert AzothErrors.ZeroAddress();
        allowedSwappers[swapper] = allowed;
    }

    // ═══════════════════════════════════════════════════════════
    //                    ERC-4626 OVERRIDES
    // ═══════════════════════════════════════════════════════════

    /// @notice Total vault assets denominated in the volatile token, computed as net equity.
    ///         Drives all ERC-4626 share math (previewDeposit, convertToShares, etc.).
    /// @dev    equity = ALM collateral value − outstanding CDP debt (floored at 0).
    function totalAssets() public view override returns (uint256) {
        uint256 equityUSD = _totalEquityUSD();
        if (equityUSD == 0) return 0;
        uint256 volatilePrice = oracle.getPrice(asset());
        return (equityUSD * (10 ** _assetDecimals())) / volatilePrice;
    }

    /// @notice Maximum volatile tokens a receiver can deposit, capped by CDP liquidity.
    ///         The limit is global (shared across all depositors) so the `receiver` param is unused.
    function maxDeposit(address) public view override returns (uint256) {
        uint256 available = cdp.availableLiquidity();
        if (available == 0) return 0;
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 availableUSD = (available * stablePrice) / (10 ** stableDecimals);
        return (availableUSD * (10 ** _assetDecimals())) / volatilePrice;
    }

    /// @notice Maximum vault shares a receiver can mint, derived from `maxDeposit`.
    function maxMint(address receiver) public view override returns (uint256) {
        return previewDeposit(maxDeposit(receiver));
    }

    /// @dev Wrap ERC-4626 deposit with reentrancy protection.
    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256) {
        return super.deposit(assets, receiver);
    }

    /// @dev Wrap ERC-4626 mint with reentrancy protection.
    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256) {
        return super.mint(shares, receiver);
    }

    /// @dev Wrap ERC-4626 withdraw with reentrancy protection.
    function withdraw(uint256 assets, address receiver, address owner_) public override nonReentrant returns (uint256) {
        return super.withdraw(assets, receiver, owner_);
    }

    /// @dev Wrap ERC-4626 redeem with reentrancy protection.
    function redeem(uint256 shares, address receiver, address owner_) public override nonReentrant returns (uint256) {
        return super.redeem(shares, receiver, owner_);
    }

    /// @dev Core deposit logic: pull WETH → borrow USDC → deposit into ALM → post collateral to CDP.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (assets == 0) revert AzothErrors.ZeroAmount();

        // 1. Pull volatile tokens from the caller
        SafeERC20.safeTransferFrom(IERC20(asset()), caller, address(this), assets);

        // 2. Borrow the equivalent stable amount from the CDP
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stableToBorrow = AthanorLib.toStableAmount(assets, volatilePrice, _assetDecimals(), stableDecimals);
        if (cdp.availableLiquidity() < stableToBorrow) revert AzothErrors.InsufficientLiquidity();
        cdp.borrow(stableToBorrow);

        // 3. Deposit both tokens into the ALM (passive rebalance occurs inside)
        bool volatileIsToken0 = asset() == alm.token0();
        (uint256 amt0, uint256 amt1) = AthanorLib.sortAmounts(volatileIsToken0, assets, stableToBorrow);
        IERC20(asset()).forceApprove(address(alm), assets);
        stableAsset.forceApprove(address(alm), stableToBorrow);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        // 4. Post the received ALM LP shares as collateral in the CDP
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        _mint(receiver, shares);
        emit Deposit(caller, receiver, assets, shares);
    }

    /// @dev Core withdraw logic: burn shares → unwind ALM → repay CDP debt → return tokens.
    ///      Standard ERC-4626 path. Any residual stables after debt repayment are returned
    ///      alongside the volatile tokens (users receive both WETH and USDC).
    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares) internal override {
        if (caller != owner_) {
            _spendAllowance(owner_, caller, shares);
        }

        uint256 supply = totalSupply();
        _burn(owner_, shares);

        // Proportional unwind
        uint256 shareRatio = (shares * WAD) / supply;
        uint256 almSharesToRedeem = (cdp.collateralOf(address(this)) * shareRatio) / WAD;
        uint256 debtToRepay = (cdp.debtOf(address(this)) * shareRatio) / WAD;

        // Withdraw ALM LP collateral from CDP, then redeem for tokens
        cdp.withdrawCollateral(almSharesToRedeem);
        (uint256 out0, uint256 out1) = alm.withdraw(almSharesToRedeem, 0, 0, address(this));

        bool volatileIsToken0 = asset() == alm.token0();
        (uint256 volatileOut, uint256 stableOut) = AthanorLib.unsortAmounts(volatileIsToken0, out0, out1);

        // Repay proportional debt using available stables
        if (debtToRepay > 0) {
            uint256 repayAmount = Math.min(stableOut, debtToRepay);
            stableAsset.forceApprove(address(cdp), repayAmount);
            cdp.repay(repayAmount);
            stableOut -= repayAmount;
        }

        // Send both tokens to receiver (stables returned if debt fully covered)
        if (volatileOut > 0) SafeERC20.safeTransfer(IERC20(asset()), receiver, volatileOut);
        if (stableOut > 0) stableAsset.safeTransfer(receiver, stableOut);

        emit Withdraw(caller, receiver, owner_, assets, shares);
    }

    // ═══════════════════════════════════════════════════════════
    //            WITHDRAW WITH DEX AGGREGATOR SWAP
    // ═══════════════════════════════════════════════════════════

    /// @notice Redeem shares and receive only the volatile asset via a whitelisted DEX aggregator.
    ///         Stables resulting from the unwind are swapped to volatile before transfer.
    ///         Multiple security checks guard against malicious swapper addresses and bad prices.
    /// @param shares       Vault shares to burn.
    /// @param slippageBps  Slippage tolerance in basis points (max 1000 = 10%).
    /// @param swapper      Whitelisted DEX aggregator address.
    /// @param swapPayload  ABI-encoded calldata for the aggregator (e.g. 1inch swap route).
    /// @param receiver     Address to receive the volatile tokens.
    /// @return volatileReceived  Total volatile tokens delivered to `receiver`.
    function withdrawWithSwap(uint256 shares, uint256 slippageBps, address swapper, bytes calldata swapPayload, address receiver)
        external
        nonReentrant
        returns (uint256 volatileReceived)
    {
        // ── Input validation ──────────────────────────────────
        if (shares == 0) revert AzothErrors.ZeroShares();
        if (slippageBps > MAX_SLIPPAGE_BPS) revert AzothErrors.SlippageExceeded();
        if (!allowedSwappers[swapper]) revert AzothErrors.NotAuthorized();
        if (receiver == address(0)) revert AzothErrors.ZeroAddress();
        // Prevent using protocol contracts as the swapper
        if (swapper == address(this) || swapper == address(alm) || swapper == address(cdp)) {
            revert AzothErrors.NotAuthorized();
        }

        // ── Burn shares and compute proportional unwind ───────
        uint256 supply = totalSupply() + shares; // supply before burn
        _burn(msg.sender, shares);
        uint256 shareRatio = (shares * WAD) / supply;
        uint256 almSharesToRedeem = (cdp.collateralOf(address(this)) * shareRatio) / WAD;
        uint256 debtToRepay = (cdp.debtOf(address(this)) * shareRatio) / WAD;

        // ── Unwind position ───────────────────────────────────
        cdp.withdrawCollateral(almSharesToRedeem);
        (uint256 out0, uint256 out1) = alm.withdraw(almSharesToRedeem, 0, 0, address(this));

        bool volatileIsToken0 = asset() == alm.token0();
        (uint256 volatileOut, uint256 stableOut) = AthanorLib.unsortAmounts(volatileIsToken0, out0, out1);

        // ── Repay debt with available stables ─────────────────
        if (debtToRepay > 0 && stableOut > 0) {
            uint256 repayFromBalance = Math.min(stableOut, debtToRepay);
            stableAsset.forceApprove(address(cdp), repayFromBalance);
            cdp.repay(repayFromBalance);
            stableOut -= repayFromBalance;
            debtToRepay -= repayFromBalance;
        }

        // ── If debt remains, swap volatile → stable to cover it ──
        if (debtToRepay > 0) {
            uint256 volatilePrice = oracle.getPrice(asset());
            uint256 stablePrice = oracle.getPrice(address(stableAsset));
            uint256 expectedCost = AthanorLib.stableToVolatileEquiv(debtToRepay, stablePrice, stableDecimals, volatilePrice, _assetDecimals());
            uint256 maxIn = Math.min((expectedCost * (10_000 + slippageBps)) / 10_000, volatileOut);

            uint256 stableBefore = stableAsset.balanceOf(address(this));
            uint256 volatileBefore = IERC20(asset()).balanceOf(address(this));

            IERC20(asset()).forceApprove(swapper, maxIn);
            (bool ok,) = swapper.call(swapPayload);
            if (!ok) revert AzothErrors.SwapFailed();
            IERC20(asset()).forceApprove(swapper, 0); // clear residual allowance

            uint256 stablesReceived = stableAsset.balanceOf(address(this)) - stableBefore;
            if (stablesReceived < debtToRepay) revert AzothErrors.SlippageExceeded();
            uint256 volatileSpent = volatileBefore - IERC20(asset()).balanceOf(address(this));
            if (volatileSpent > maxIn) revert AzothErrors.SlippageExceeded();

            volatileOut -= volatileSpent;
            stableOut += stablesReceived;

            stableAsset.forceApprove(address(cdp), debtToRepay);
            cdp.repay(debtToRepay);
            stableOut -= debtToRepay;
        }

        // ── Swap any residual stables → volatile ──────────────
        if (stableOut > 0) {
            uint256 volatilePrice = oracle.getPrice(asset());
            uint256 stablePrice = oracle.getPrice(address(stableAsset));
            uint256 minVolatileOut = AthanorLib.stableToVolatileMin(stableOut, stablePrice, stableDecimals, volatilePrice, _assetDecimals(), slippageBps);

            uint256 volatileBefore = IERC20(asset()).balanceOf(address(this));
            uint256 stableBefore = stableAsset.balanceOf(address(this));

            stableAsset.forceApprove(swapper, stableOut);
            (bool ok,) = swapper.call(swapPayload);
            if (!ok) revert AzothErrors.SwapFailed();
            stableAsset.forceApprove(swapper, 0); // clear residual allowance

            uint256 volatileGained = IERC20(asset()).balanceOf(address(this)) - volatileBefore;
            if (volatileGained < minVolatileOut) revert AzothErrors.SlippageExceeded();
            uint256 stablesSpent = stableBefore - stableAsset.balanceOf(address(this));
            if (stablesSpent > stableOut) revert AzothErrors.SlippageExceeded();

            volatileOut += volatileGained;
        }

        // ── Deliver volatile tokens ───────────────────────────
        volatileReceived = volatileOut;
        if (volatileReceived > 0) {
            SafeERC20.safeTransfer(IERC20(asset()), receiver, volatileReceived);
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                     CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @notice Add more volatile tokens as collateral without taking new debt.
    ///         Improves the vault's collateral ratio and mints proportional shares to `receiver`.
    /// @param volatileAmount  Volatile tokens to add (native decimals).
    /// @param receiver        Address to receive the newly minted vault shares.
    /// @return shares         Vault shares minted.
    function addCollateral(uint256 volatileAmount, address receiver) external nonReentrant returns (uint256 shares) {
        if (volatileAmount == 0) revert AzothErrors.ZeroAmount();
        if (receiver == address(0)) revert AzothErrors.ZeroAddress();
        SafeERC20.safeTransferFrom(IERC20(asset()), msg.sender, address(this), volatileAmount);

        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stableNeeded = AthanorLib.toStableAmount(volatileAmount, volatilePrice, _assetDecimals(), stableDecimals);
        uint256 stableToUse = Math.min(stableNeeded, cdp.availableLiquidity());

        if (stableToUse > 0) cdp.borrow(stableToUse);

        bool volatileIsToken0 = asset() == alm.token0();
        (uint256 amt0, uint256 amt1) = AthanorLib.sortAmounts(volatileIsToken0, volatileAmount, stableToUse);
        IERC20(asset()).forceApprove(address(alm), volatileAmount);
        if (stableToUse > 0) stableAsset.forceApprove(address(alm), stableToUse);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Repay any borrowed stable that wasn't consumed by the ALM deposit
        if (stableToUse > 0) {
            uint256 stableBalance = stableAsset.balanceOf(address(this));
            if (stableBalance > 0) {
                uint256 repayAmt = Math.min(stableBalance, stableToUse);
                stableAsset.forceApprove(address(cdp), repayAmt);
                cdp.repay(repayAmt);
            }
        }

        shares = previewDeposit(volatileAmount);
        _mint(receiver, shares);
        emit CollateralAdded(msg.sender, volatileAmount, shares);
    }

    /// @notice Repay vault-level CDP debt with stablecoins to improve the collateral ratio.
    ///         Mints proportional vault shares to `receiver` as a reward.
    /// @param stableAmount  Stable tokens to repay (native decimals); capped at current debt.
    /// @param receiver      Address to receive the newly minted vault shares.
    /// @return shares       Vault shares minted.
    function repayDebt(uint256 stableAmount, address receiver) external nonReentrant returns (uint256 shares) {
        if (stableAmount == 0) revert AzothErrors.ZeroAmount();
        if (receiver == address(0)) revert AzothErrors.ZeroAddress();
        uint256 currentDebt = cdp.debtOf(address(this));
        if (currentDebt == 0) revert AzothErrors.NoDebt();

        uint256 repayAmount = Math.min(stableAmount, currentDebt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        stableAsset.forceApprove(address(cdp), repayAmount);
        cdp.repay(repayAmount);

        // Compute equivalent volatile value to determine share issuance
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 repaidValueUSD = (repayAmount * stablePrice) / (10 ** stableDecimals);
        uint256 equivVolatile = (repaidValueUSD * (10 ** _assetDecimals())) / volatilePrice;
        shares = previewDeposit(equivVolatile);
        _mint(receiver, shares);

        emit DebtRepaid(msg.sender, repayAmount, shares);
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Current vault-level collateral ratio (WAD).
    ///         Delegates to the CDP's collateral-ratio calculation for this vault.
    function getCollateralRatio() public view returns (uint256) {
        return cdp.getCollateralRatio(address(this));
    }

    /// @notice Detailed position snapshot for a single user.
    /// @param user  Address to query.
    /// @return pos  `UserPosition` struct with shares, equity, proportional debt and collateral.
    function getUserPosition(address user) external view returns (UserPosition memory pos) {
        uint256 userShares = balanceOf(user);
        uint256 supply = totalSupply();
        if (supply == 0) return pos;

        uint256 shareRatio = (userShares * WAD) / supply;
        pos.shares = userShares;
        pos.proportionalDebt = (cdp.debtOf(address(this)) * shareRatio) / WAD;
        pos.proportionalCollateral = (cdp.collateralOf(address(this)) * shareRatio) / WAD;
        pos.equityUSD = (_totalEquityUSD() * shareRatio) / WAD;
    }

    /// @notice Total vault equity in USD (WAD). Used internally by `totalAssets`.
    function totalEquityUSD() external view returns (uint256) {
        return _totalEquityUSD();
    }

    // ═══════════════════════════════════════════════════════════
    //                       INTERNALS
    // ═══════════════════════════════════════════════════════════

    /// @dev Compute net equity: collateral USD value minus outstanding debt USD value.
    function _totalEquityUSD() internal view returns (uint256) {
        uint256 collValueUSD = cdp.collateralValueOf(address(this));
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        return AthanorLib.totalEquityUSD(collValueUSD, cdp.debtOf(address(this)), stablePrice, stableDecimals);
    }

    /// @dev ERC-4626 asset decimals. Equals the volatile token's decimal count.
    function _assetDecimals() internal view returns (uint8) {
        return decimals();
    }
}
