// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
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
contract Athanor is IAthanor, ERC4626Upgradeable, OwnableUpgradeable, PausableUpgradeable, ReentrancyGuardTransient, UUPSUpgradeable {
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

    /// @notice Internal slippage tolerance in basis points for ALM deposits (default 200 = 2%).
    uint256 public internalSlippageBps;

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
    function initialize(
        address _volatileAsset,
        address _stableAsset,
        address _alm,
        address _cdp,
        address _oracle,
        uint8 _stableDecimals,
        address _swapRouter,
        address _owner
    ) external initializer {
        __ERC4626_init(IERC20(_volatileAsset));
        __ERC20_init("Azoth Vault", "azVault");
        __Ownable_init(_owner);
        stableAsset = IERC20(_stableAsset);
        alm = Transmuter(_alm);
        cdp = Arcanum(_cdp);
        oracle = IPythia(_oracle);
        stableDecimals = _stableDecimals;
        internalSlippageBps = 50; // 0.5% default
        if (_swapRouter != address(0)) allowedSwappers[_swapRouter] = true;
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                    SWAPPER WHITELIST
    // ═══════════════════════════════════════════════════════════

    /// @notice Pause all deposits, withdrawals, and swaps.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause the contract.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Add or remove a DEX aggregator address from the swapper whitelist.
    ///         Only whitelisted addresses may be supplied to `withdrawWithSwap`.
    /// @param swapper  DEX aggregator router address.
    /// @param allowed  True to whitelist, false to remove.
    function setAllowedSwapper(address swapper, bool allowed) external onlyOwner {
        if (swapper == address(0)) revert AzothErrors.ZeroAddress();
        allowedSwappers[swapper] = allowed;
    }

    /// @notice Update the internal slippage tolerance for ALM deposits.
    /// @param _bps  Slippage in basis points (e.g. 200 = 2%). Max 1000 (10%).
    function setInternalSlippageBps(uint256 _bps) external onlyOwner {
        if (_bps > MAX_SLIPPAGE_BPS) revert AzothErrors.SlippageExceeded();
        internalSlippageBps = _bps;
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
    function deposit(uint256 assets, address receiver) public override nonReentrant whenNotPaused returns (uint256) {
        return super.deposit(assets, receiver);
    }

    /// @dev Wrap ERC-4626 mint with reentrancy protection.
    function mint(uint256 shares, address receiver) public override nonReentrant whenNotPaused returns (uint256) {
        return super.mint(shares, receiver);
    }

    /// @dev Wrap ERC-4626 withdraw with reentrancy protection.
    function withdraw(uint256 assets, address receiver, address owner_) public override nonReentrant whenNotPaused returns (uint256) {
        return super.withdraw(assets, receiver, owner_);
    }

    /// @dev Wrap ERC-4626 redeem with reentrancy protection.
    function redeem(uint256 shares, address receiver, address owner_) public override nonReentrant whenNotPaused returns (uint256) {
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
        uint256 slipMul = 10_000 - internalSlippageBps;
        uint256 minAmt0 = (amt0 * slipMul) / 10_000;
        uint256 minAmt1 = (amt1 * slipMul) / 10_000;
        (uint256 almShares,,) = alm.deposit(amt0, amt1, minAmt0, minAmt1, address(this));

        // 4. Post the received ALM LP shares as collateral in the CDP
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        _mint(receiver, shares);
        _enforceHealthyCR();
        emit Deposit(caller, receiver, assets, shares);
        _emitPriceSnapshot();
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

        (uint256 almSharesToRedeem, uint256 debtToRepay) =
            AthanorLib.calcProportionalUnwind(shares, supply, totalSupply(), cdp.collateralOf(address(this)), cdp.debtOf(address(this)));

        (uint256 volatileOut, uint256 stableOut) = _redeemALMShares(almSharesToRedeem);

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

        _enforceHealthyCR();
        emit Withdraw(caller, receiver, owner_, assets, shares);
        _emitPriceSnapshot();
    }

    // ═══════════════════════════════════════════════════════════
    //            WITHDRAW WITH DEX AGGREGATOR SWAP
    // ═══════════════════════════════════════════════════════════

    /// @notice Redeem shares and receive only the volatile asset via a whitelisted DEX aggregator.
    ///         Stables resulting from the unwind are swapped to volatile before transfer.
    ///         Multiple security checks guard against malicious swapper addresses and bad prices.
    /// @param shares              Vault shares to burn.
    /// @param slippageBps         Slippage tolerance in basis points (max 1000 = 10%).
    /// @param swapper             Whitelisted DEX aggregator address.
    /// @param debtCoverPayload    ABI-encoded calldata for volatile→stable swap (covers remaining debt).
    /// @param residualSwapPayload ABI-encoded calldata for stable→volatile swap (converts leftover stables).
    /// @param receiver            Address to receive the volatile tokens.
    /// @return volatileReceived   Total volatile tokens delivered to `receiver`.
    function withdrawWithSwap(
        uint256 shares,
        uint256 slippageBps,
        address swapper,
        bytes calldata debtCoverPayload,
        bytes calldata residualSwapPayload,
        address receiver,
        address owner_
    ) external nonReentrant whenNotPaused returns (uint256 volatileReceived) {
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
        if (msg.sender != owner_) {
            _spendAllowance(owner_, msg.sender, shares);
        }
        uint256 supply = totalSupply();
        _burn(owner_, shares);

        (uint256 almSharesToRedeem, uint256 debtToRepay) =
            AthanorLib.calcProportionalUnwind(shares, supply, totalSupply(), cdp.collateralOf(address(this)), cdp.debtOf(address(this)));

        // ── Unwind position ────────────────────────────────────
        (uint256 volatileOut, uint256 stableOut) = _redeemALMShares(almSharesToRedeem);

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
            uint256 maxIn = AthanorLib.calcDebtCoverMaxIn(
                debtToRepay, oracle.getPrice(address(stableAsset)), stableDecimals, oracle.getPrice(asset()), _assetDecimals(), slippageBps, volatileOut
            );

            (uint256 stablesReceived, uint256 volatileSpent) = _executeSwap(swapper, IERC20(asset()), stableAsset, maxIn, debtCoverPayload);
            if (stablesReceived < debtToRepay) revert AzothErrors.SlippageExceeded();
            if (volatileSpent > maxIn) revert AzothErrors.SlippageExceeded();

            volatileOut -= volatileSpent;
            stableOut += stablesReceived;

            stableAsset.forceApprove(address(cdp), debtToRepay);
            cdp.repay(debtToRepay);
            stableOut -= debtToRepay;
        }

        // ── Swap any residual stables → volatile ──────────────
        if (stableOut > 0) {
            uint256 minVolatileOut = AthanorLib.stableToVolatileMin(
                stableOut, oracle.getPrice(address(stableAsset)), stableDecimals, oracle.getPrice(asset()), _assetDecimals(), slippageBps
            );

            (uint256 volatileGained, uint256 stablesSpent) = _executeSwap(swapper, stableAsset, IERC20(asset()), stableOut, residualSwapPayload);
            if (volatileGained < minVolatileOut) revert AzothErrors.SlippageExceeded();
            if (stablesSpent > stableOut) revert AzothErrors.SlippageExceeded();

            volatileOut += volatileGained;
        }

        // ── Deliver volatile tokens ───────────────────────────
        volatileReceived = volatileOut;
        if (volatileReceived > 0) {
            SafeERC20.safeTransfer(IERC20(asset()), receiver, volatileReceived);
        }

        _enforceHealthyCR();
        _emitPriceSnapshot();
    }

    // ═══════════════════════════════════════════════════════════
    //                     CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @notice Add more volatile tokens as collateral without taking new debt.
    ///         Improves the vault's collateral ratio and mints proportional shares to `receiver`.
    /// @param volatileAmount  Volatile tokens to add (native decimals).
    /// @param receiver        Address to receive the newly minted vault shares.
    /// @return shares         Vault shares minted.
    function addCollateral(uint256 volatileAmount, uint256 stableAmount, address receiver) external nonReentrant whenNotPaused returns (uint256 shares) {
        if (volatileAmount == 0 && stableAmount == 0) revert AzothErrors.ZeroAmount();
        if (receiver == address(0)) revert AzothErrors.ZeroAddress();

        // Snapshot BEFORE state changes so share price isn't inflated by the collateral we're about to add
        uint256 currentAssets = totalAssets();
        uint256 currentSupply = totalSupply();

        // Pull tokens from caller (no borrowing — pure collateral addition)
        if (volatileAmount > 0) SafeERC20.safeTransferFrom(IERC20(asset()), msg.sender, address(this), volatileAmount);
        if (stableAmount > 0) SafeERC20.safeTransferFrom(stableAsset, msg.sender, address(this), stableAmount);

        // Deposit into ALM — it will use amounts in the current pool ratio
        bool volatileIsToken0 = asset() == alm.token0();
        (uint256 amt0, uint256 amt1) = AthanorLib.sortAmounts(volatileIsToken0, volatileAmount, stableAmount);
        if (volatileAmount > 0) IERC20(asset()).forceApprove(address(alm), volatileAmount);
        if (stableAmount > 0) stableAsset.forceApprove(address(alm), stableAmount);

        // No slippage minimums — addCollateral accepts arbitrary token ratios and
        // the ALM constrains to the pool ratio, refunding the excess below.
        // The TWAP check inside the ALM deposit prevents price manipulation.
        (uint256 almShares, uint256 used0, uint256 used1) = alm.deposit(amt0, amt1, 0, 0, address(this));

        // Post ALM shares as collateral (no new debt created)
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Refund any tokens not consumed by the ALM (ratio mismatch)
        (uint256 usedVolatile, uint256 usedStable) = AthanorLib.unsortAmounts(volatileIsToken0, used0, used1);
        if (volatileAmount > usedVolatile) {
            SafeERC20.safeTransfer(IERC20(asset()), msg.sender, volatileAmount - usedVolatile);
        }
        if (stableAmount > usedStable) {
            SafeERC20.safeTransfer(stableAsset, msg.sender, stableAmount - usedStable);
        }

        // Mint vault shares based on USD value of what was actually consumed
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 addedValueUSD = (usedVolatile * volatilePrice) / (10 ** _assetDecimals()) + (usedStable * stablePrice) / (10 ** stableDecimals);
        uint256 addedVolatileEquiv = (addedValueUSD * (10 ** _assetDecimals())) / volatilePrice;
        shares = (currentSupply == 0) ? addedVolatileEquiv : (addedVolatileEquiv * currentSupply) / currentAssets;
        _mint(receiver, shares);

        emit CollateralAdded(msg.sender, usedVolatile, usedStable, shares);
    }

    /// @notice Repay vault-level CDP debt with stablecoins to improve the collateral ratio.
    ///         Mints proportional vault shares to `receiver` as a reward.
    /// @param stableAmount  Stable tokens to repay (native decimals); capped at current debt.
    /// @param receiver      Address to receive the newly minted vault shares.
    /// @return shares       Vault shares minted.
    function repayDebt(uint256 stableAmount, address receiver) external nonReentrant whenNotPaused returns (uint256 shares) {
        if (stableAmount == 0) revert AzothErrors.ZeroAmount();
        if (receiver == address(0)) revert AzothErrors.ZeroAddress();
        uint256 currentDebt = cdp.debtOf(address(this));
        if (currentDebt == 0) revert AzothErrors.NoDebt();

        // Snapshot BEFORE state changes so share price isn't inflated by the debt reduction
        uint256 currentAssets = totalAssets();
        uint256 currentSupply = totalSupply();
        if (currentAssets == 0 && currentSupply > 0) revert AzothErrors.VaultInsolvent();

        uint256 repayAmount = Math.min(stableAmount, currentDebt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        stableAsset.forceApprove(address(cdp), repayAmount);
        cdp.repay(repayAmount);

        // Use pre-mutation values so the caller isn't shortchanged by the equity increase they just caused
        shares = AthanorLib.calcRepayShares(
            repayAmount, oracle.getPrice(address(stableAsset)), stableDecimals, oracle.getPrice(asset()), _assetDecimals(), currentSupply, currentAssets
        );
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

    /// @dev Withdraw ALM LP collateral from CDP, redeem for tokens, and unsort into (volatile, stable).
    function _redeemALMShares(uint256 almSharesToRedeem) internal returns (uint256 volatileOut, uint256 stableOut) {
        cdp.withdrawCollateral(almSharesToRedeem);
        (uint256 expTotal0, uint256 expTotal1) = alm.getTotalAmounts();
        uint256 almSupply = IERC20(address(alm)).totalSupply();
        uint256 expOut0 = AthanorLib.calcExpectedALMOut(expTotal0, almSharesToRedeem, almSupply);
        uint256 expOut1 = AthanorLib.calcExpectedALMOut(expTotal1, almSharesToRedeem, almSupply);
        (uint256 out0, uint256 out1) = alm.withdraw(almSharesToRedeem, expOut0, expOut1, address(this));
        bool volatileIsToken0 = asset() == alm.token0();
        (volatileOut, stableOut) = AthanorLib.unsortAmounts(volatileIsToken0, out0, out1);
    }

    /// @dev Execute a swap via a whitelisted DEX aggregator with balance-snapshot validation.
    ///      Returns the amounts gained/spent. Reverts on swap failure.
    function _executeSwap(address swapper, IERC20 tokenIn, IERC20 tokenOut, uint256 approveAmount, bytes calldata payload)
        internal
        returns (uint256 gained, uint256 spent)
    {
        uint256 outBefore = tokenOut.balanceOf(address(this));
        uint256 inBefore = tokenIn.balanceOf(address(this));

        tokenIn.forceApprove(swapper, approveAmount);
        (bool ok,) = swapper.call(payload);
        if (!ok) revert AzothErrors.SwapFailed();
        tokenIn.forceApprove(swapper, 0);

        gained = tokenOut.balanceOf(address(this)) - outBefore;
        spent = inBefore - tokenIn.balanceOf(address(this));
    }

    /// @dev Compute net equity: collateral USD value minus outstanding debt USD value.
    function _totalEquityUSD() internal view returns (uint256) {
        uint256 collValueUSD = cdp.collateralValueOf(address(this));
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        return AthanorLib.totalEquityUSD(collValueUSD, cdp.debtOf(address(this)), stablePrice, stableDecimals);
    }

    /// @dev Enforce that the vault's CDP position is healthy.
    ///      When collateral is zero and only dust-level debt remains, auto-repay it
    ///      from idle stables to prevent accumulation of bad debt over many cycles.
    ///      For non-dust amounts, delegates to `cdp.checkCR()`.
    function _enforceHealthyCR() internal {
        uint256 debt = cdp.debtOf(address(this));
        uint256 collateral = cdp.collateralOf(address(this));
        if (debt > 0 && collateral == 0) {
            // $0.50 for 6-decimal stables — absorbs LP rounding and minor
            // token-ratio drift from Uniswap V3 position rebalancing
            uint256 dustThreshold = 5 * 10 ** (uint256(stableDecimals) - 1);
            if (debt > dustThreshold) revert AzothErrors.CRTooLow();
            // Auto-repay dust debt from idle stables to prevent accumulation
            uint256 available = stableAsset.balanceOf(address(this));
            if (available >= debt) {
                stableAsset.forceApprove(address(cdp), debt);
                cdp.repay(debt);
            }
            return;
        }
        cdp.checkCR();
    }

    /// @dev ERC-4626 asset decimals. Equals the volatile token's decimal count.
    function _assetDecimals() internal view returns (uint8) {
        return decimals();
    }

    /// @dev Emit a PriceSnapshot event with current vault share price and ALM share price.
    ///      Called after Deposit, Withdraw, and WithdrawWithSwap for backend indexing.
    function _emitPriceSnapshot() internal {
        uint256 vaultSharePrice;
        uint256 supply = totalSupply();
        if (supply > 0) {
            vaultSharePrice = (totalAssets() * WAD) / supply;
        }

        uint256 almSharePriceUSD;
        uint256 almSupply = IERC20(address(alm)).totalSupply();
        if (almSupply > 0) {
            (uint256 total0, uint256 total1) = alm.getTotalAmounts();
            uint256 value0 = oracle.getValueUSD(alm.token0(), total0);
            uint256 value1 = oracle.getValueUSD(alm.token1(), total1);
            almSharePriceUSD = ((value0 + value1) * WAD) / almSupply;
        }

        emit PriceSnapshot(vaultSharePrice, almSharePriceUSD);
    }
}
