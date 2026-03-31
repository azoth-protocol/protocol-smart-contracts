// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IArcanum } from "../interfaces/IArcanum.sol";
import { IPythia } from "../interfaces/IPythia.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";
import { ArcanumLib } from "./ArcanumLib.sol";

/// @title Arcanum — Collateralized Debt Position / Lending Pool
/// @notice Two-sided lending pool:
///           • Stablecoin suppliers earn pro-rata yield from ALM trading fees (both tokens).
///           • Athanor (authorized borrower) borrows stables against ALM LP collateral.
///         Liquidations are permissionless — any address may repay an undercollateralized
///         position and receive the seized ALM shares plus a bonus.
/// @dev    UUPS upgradeable. Pure math is delegated to ArcanumLib.
contract Arcanum is IArcanum, OwnableUpgradeable, PausableUpgradeable, ReentrancyGuardTransient, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;
    uint256 constant BP = 10_000;
    uint256 constant MAX_LIQUIDATION_BONUS = 2000; // 20% cap

    // ═══════════════════════════════════════════════════════════
    //                        STORAGE
    // ═══════════════════════════════════════════════════════════

    /// @notice The stablecoin used for supply, debt, and fees (e.g. USDC).
    IERC20 public stableAsset;

    /// @notice The ALM LP token accepted as collateral.
    IERC20 public almToken;

    /// @notice Price oracle for collateral valuation.
    IPythia public oracle;

    /// @notice Native decimals of `stableAsset` (e.g. 6 for USDC).
    uint8 public stableDecimals;

    // Supply side ─────────────────────────────────────────────

    /// @notice Stable balance each supplier has deposited.
    mapping(address => uint256) public suppliedAmount;

    /// @notice Total stable tokens currently deposited by all suppliers.
    uint256 public totalSupplied;

    /// @notice Total stable tokens currently borrowed (outstanding debt).
    uint256 public totalBorrowed;

    /// @notice Tracks the total stable fees received, used to verify notifyFees transfers.
    uint256 public totalFeesReceived;

    /// @notice Tracks the total stable fees claimed by suppliers.
    uint256 public totalFeesClaimed;

    /// @notice Global accumulated stable fee per unit of supply (WAD-scaled).
    uint256 public accFeePerSupply;

    /// @notice Per-supplier stable fee checkpoint; prevents double-claiming.
    mapping(address => uint256) public supplierFeeDebt;

    // Borrow side ─────────────────────────────────────────────

    /// @notice Outstanding borrow positions keyed by borrower address.
    mapping(address => BorrowerPosition) public positions;

    // Config ──────────────────────────────────────────────────

    /// @notice Minimum collateral ratio before a position can be liquidated (WAD).
    uint256 public liquidationCR;

    /// @notice Liquidation bonus in basis points (e.g. 500 = 5%).
    uint256 public liquidationBonus;

    /// @notice Addresses permitted to call `borrow` and `postCollateral`.
    mapping(address => bool) public authorizedBorrowers;

    // Volatile fee tracking ───────────────────────────────────

    /// @notice The volatile asset received as fees (e.g. WETH).
    IERC20 public volatileAsset;

    /// @notice Global accumulated volatile fee per unit of supply (WAD-scaled).
    uint256 public accVolatileFeePerSupply;

    /// @notice Per-supplier volatile fee checkpoint; prevents double-claiming.
    mapping(address => uint256) public supplierVolatileFeeDebt;

    /// @notice Total volatile fees received from ALM.
    uint256 public totalVolatileFeesReceived;

    /// @notice Total volatile fees claimed by suppliers.
    uint256 public totalVolatileFeesClaimed;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the CDP pool.
    /// @param _stableAsset    Stablecoin address (e.g. USDC on Arbitrum).
    /// @param _almToken       ALM LP token used as collateral.
    /// @param _oracle         Price oracle for valuing ALM collateral.
    /// @param _stableDecimals Native decimals of the stable asset.
    /// @param _liquidationCR  Minimum CR for healthy positions (WAD, e.g. 1.3e18).
    /// @param _owner          Initial contract owner.
    function initialize(address _stableAsset, address _almToken, address _oracle, uint8 _stableDecimals, uint256 _liquidationCR, address _owner)
        external
        initializer
    {
        __Ownable_init(_owner);
        stableAsset = IERC20(_stableAsset);
        almToken = IERC20(_almToken);
        oracle = IPythia(_oracle);
        stableDecimals = _stableDecimals;
        liquidationCR = _liquidationCR;
        liquidationBonus = 500; // 5% default
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                       MODIFIERS
    // ═══════════════════════════════════════════════════════════

    /// @dev Reverts if `msg.sender` is not in the authorized borrower whitelist.
    modifier onlyAuthorizedBorrower() {
        if (!authorizedBorrowers[msg.sender]) revert AzothErrors.NotAuthorized();
        _;
    }

    // ═══════════════════════════════════════════════════════════
    //                         ADMIN
    // ═══════════════════════════════════════════════════════════

    /// @notice Grant or revoke borrowing rights for an address (e.g. Athanor).
    /// @param borrower  Address to update.
    /// @param status    True to authorize, false to revoke.
    function setAuthorizedBorrower(address borrower, bool status) external onlyOwner {
        authorizedBorrowers[borrower] = status;
    }

    /// @notice Set the volatile asset used for fee distribution (e.g. WETH).
    ///         Must be called after initialize when adding dual-token fee support.
    /// @param _volatileAsset  Volatile token address.
    function setVolatileAsset(address _volatileAsset) external onlyOwner {
        if (_volatileAsset == address(0)) revert AzothErrors.ZeroAddress();
        volatileAsset = IERC20(_volatileAsset);
    }

    /// @notice Update the minimum collateral ratio that protects a position from liquidation.
    /// @param _liquidationCR New CR floor in WAD (e.g. 1.3e18).
    function setLiquidationCR(uint256 _liquidationCR) external onlyOwner {
        liquidationCR = _liquidationCR;
    }

    /// @notice Update the liquidation bonus.
    /// @param _liquidationBonus New bonus in basis points (e.g. 500 = 5%). Max 20%.
    function setLiquidationBonus(uint256 _liquidationBonus) external onlyOwner {
        if (_liquidationBonus > MAX_LIQUIDATION_BONUS) revert AzothErrors.ExceedsBounds();
        liquidationBonus = _liquidationBonus;
    }

    /// @notice Pause critical state-changing functions.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause the contract.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Recover tokens accidentally sent to this contract.
    ///         Cannot sweep the stable asset, volatile asset (fee funds), or the ALM token (collateral).
    /// @param token  ERC-20 token address to recover.
    /// @param to     Recipient address.
    function sweepToken(address token, address to) external onlyOwner {
        if (token == address(stableAsset) || token == address(almToken) || token == address(volatileAsset)) {
            revert AzothErrors.NotAuthorized();
        }
        IERC20(token).safeTransfer(to, IERC20(token).balanceOf(address(this)));
    }

    // ═══════════════════════════════════════════════════════════
    //                       SUPPLY SIDE
    // ═══════════════════════════════════════════════════════════

    /// @notice Deposit stablecoins to earn a share of ALM trading fees (both tokens).
    ///         Any pending fees are claimed before the balance is updated.
    /// @param amount  Stable token amount to deposit (native decimals).
    function supply(uint256 amount) external nonReentrant whenNotPaused {
        _claimFees(msg.sender);
        stableAsset.safeTransferFrom(msg.sender, address(this), amount);
        suppliedAmount[msg.sender] += amount;
        totalSupplied += amount;
        _syncFeeDebt(msg.sender);
        emit Supplied(msg.sender, amount);
    }

    /// @notice Withdraw previously supplied stablecoins.
    ///         Pending fees are claimed first. Reverts if insufficient liquidity is available.
    /// @param amount  Stable token amount to withdraw (native decimals).
    function withdrawSupply(uint256 amount) external nonReentrant whenNotPaused {
        _claimFees(msg.sender);
        if (suppliedAmount[msg.sender] < amount) revert AzothErrors.InsufficientSupply();
        if (availableLiquidity() < amount) revert AzothErrors.InsufficientLiquidity();
        suppliedAmount[msg.sender] -= amount;
        totalSupplied -= amount;
        _syncFeeDebt(msg.sender);
        stableAsset.safeTransfer(msg.sender, amount);
        emit SupplyWithdrawn(msg.sender, amount);
    }

    /// @notice Claim all accumulated trading-fee yield (both tokens) for the caller.
    function claimFees() external nonReentrant {
        _claimFees(msg.sender);
    }

    // ═══════════════════════════════════════════════════════════
    //                       BORROW SIDE
    // ═══════════════════════════════════════════════════════════

    /// @notice Borrow stablecoins against posted ALM LP collateral.
    ///         Only authorized borrowers (Athanor) may call this.
    /// @param amount  Stable amount to borrow (native decimals).
    function borrow(uint256 amount) external onlyAuthorizedBorrower nonReentrant whenNotPaused {
        if (availableLiquidity() < amount) revert AzothErrors.InsufficientLiquidity();
        positions[msg.sender].debt += amount;
        totalBorrowed += amount;
        stableAsset.safeTransfer(msg.sender, amount);
        emit Borrowed(msg.sender, amount);
    }

    /// @notice Repay outstanding stablecoin debt.
    ///         Repayment is capped at the current debt to prevent over-repayment reverting.
    /// @param amount  Stable amount to repay (native decimals); excess is ignored.
    function repay(uint256 amount) external nonReentrant {
        BorrowerPosition storage pos = positions[msg.sender];
        uint256 repayAmount = Math.min(amount, pos.debt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        pos.debt -= repayAmount;
        totalBorrowed -= repayAmount;
        emit Repaid(msg.sender, repayAmount);
    }

    /// @notice Post ALM LP tokens as collateral to back a borrow position.
    ///         Only authorized borrowers may call this.
    /// @param almShares  ALM LP token amount to lock as collateral.
    function postCollateral(uint256 almShares) external onlyAuthorizedBorrower nonReentrant {
        almToken.safeTransferFrom(msg.sender, address(this), almShares);
        positions[msg.sender].collateral += almShares;
        emit CollateralPosted(msg.sender, almShares);
    }

    /// @notice Withdraw previously posted ALM LP collateral.
    ///         For authorized borrowers the CR check is deferred — call `checkCR` after atomic ops.
    ///         External callers must remain above `liquidationCR` after withdrawal.
    /// @param almShares  ALM LP token amount to retrieve.
    function withdrawCollateral(uint256 almShares) external nonReentrant {
        BorrowerPosition storage pos = positions[msg.sender];
        if (pos.collateral < almShares) revert AzothErrors.InsufficientCollateral();
        pos.collateral -= almShares;
        if (pos.debt > 0 && !authorizedBorrowers[msg.sender]) {
            if (getCollateralRatio(msg.sender) < liquidationCR) revert AzothErrors.CRTooLow();
        }
        almToken.safeTransfer(msg.sender, almShares);
        emit CollateralWithdrawn(msg.sender, almShares);
    }

    /// @notice Verify that an authorized borrower's position is healthy after an atomic operation.
    ///         Must be called at the end of any multi-step borrow/withdraw sequence.
    function checkCR() external view {
        BorrowerPosition memory pos = positions[msg.sender];
        if (pos.debt > 0) {
            if (pos.collateral == 0) revert AzothErrors.CRTooLow();
            if (getCollateralRatio(msg.sender) < liquidationCR) revert AzothErrors.CRTooLow();
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                     FEE DISTRIBUTION
    // ═══════════════════════════════════════════════════════════

    /// @notice Credit new fee income (both tokens) to the fee-per-supply accumulators.
    ///         Called by the ALM when it transfers its CDP fee share after a rebalance.
    ///         No-op per token if amount is zero or `totalSupplied` is zero.
    /// @param stableFees    Stable fee amount received (native decimals).
    /// @param volatileFees  Volatile fee amount received (native decimals).
    function notifyFees(uint256 stableFees, uint256 volatileFees) external nonReentrant {
        if (msg.sender != address(almToken)) revert AzothErrors.NotAuthorized();

        if (stableFees > 0 && totalSupplied > 0) {
            // Fix #1: rearranged to avoid intermediate underflow
            // feePool = balance + totalBorrowed - totalSupplied (the fee portion of the balance)
            uint256 actualBalance = stableAsset.balanceOf(address(this));
            uint256 netFees = totalFeesReceived > totalFeesClaimed ? totalFeesReceived - totalFeesClaimed : 0;
            uint256 netSupply = totalSupplied > totalBorrowed ? totalSupplied - totalBorrowed : 0;
            uint256 expectedMin = netSupply + netFees + stableFees;
            if (actualBalance < expectedMin) revert AzothErrors.InsufficientLiquidity();
            totalFeesReceived += stableFees;
            accFeePerSupply += (stableFees * WAD) / totalSupplied;
        }

        if (volatileFees > 0 && totalSupplied > 0 && address(volatileAsset) != address(0)) {
            totalVolatileFeesReceived += volatileFees;
            accVolatileFeePerSupply += (volatileFees * WAD) / totalSupplied;
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                       LIQUIDATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Liquidate an undercollateralized borrow position.
    ///         The caller repays `debtToRepay` stables and receives ALM shares worth
    ///         the repaid value plus a liquidation bonus.
    /// @param borrower    Address of the undercollateralized position owner.
    /// @param debtToRepay Stable amount to repay on behalf of the borrower (native decimals).
    function liquidate(address borrower, uint256 debtToRepay) external nonReentrant whenNotPaused {
        BorrowerPosition storage pos = positions[borrower];
        uint256 crBefore = getCollateralRatio(borrower);
        if (crBefore >= liquidationCR) revert AzothErrors.PositionHealthy();
        if (debtToRepay > pos.debt) revert AzothErrors.ExceedsDebt();

        uint256 debtValueUSD = ArcanumLib.stableToUSD(debtToRepay, oracle.getPrice(address(stableAsset)), stableDecimals);
        uint256 totalCollValueUSD = collateralValueOf(borrower);

        uint256 almSharesToSeize = ArcanumLib.calcSeizeAmount(debtToRepay, debtValueUSD, totalCollValueUSD, pos.collateral, liquidationBonus, BP);

        stableAsset.safeTransferFrom(msg.sender, address(this), debtToRepay);
        pos.debt -= debtToRepay;
        totalBorrowed -= debtToRepay;
        pos.collateral -= almSharesToSeize;
        almToken.safeTransfer(msg.sender, almSharesToSeize);

        // Fix #8: Allow partial liquidations that improve CR, even if not above threshold.
        // This prevents deadlock on deeply underwater positions.
        if (pos.debt > 0 && pos.collateral > 0) {
            uint256 crAfter = getCollateralRatio(borrower);
            if (crAfter <= crBefore) revert AzothErrors.CRTooLow();
        }

        emit Liquidated(borrower, msg.sender, debtToRepay, almSharesToSeize);
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Outstanding stable debt for a borrower.
    /// @param borrower  Address to query.
    /// @return          Debt in native stable decimals.
    function debtOf(address borrower) external view returns (uint256) {
        return positions[borrower].debt;
    }

    /// @notice ALM LP shares posted as collateral by a borrower.
    /// @param borrower  Address to query.
    /// @return          Collateral in ALM LP units.
    function collateralOf(address borrower) external view returns (uint256) {
        return positions[borrower].collateral;
    }

    /// @notice Current USD value (WAD) of all ALM collateral held by `borrower`.
    ///         Computed as `(token0Value + token1Value) × borrowerShares / totalALMSupply`.
    /// @param borrower  Address to query.
    /// @return          Collateral value in WAD.
    function collateralValueOf(address borrower) public view returns (uint256) {
        uint256 almShares = positions[borrower].collateral;
        if (almShares == 0) return 0;
        (uint256 total0, uint256 total1) = _getALMTotalAmounts();
        uint256 almSupply = almToken.totalSupply();
        if (almSupply == 0) return 0;
        uint256 value0 = oracle.getValueUSD(address(_getALMToken0()), total0);
        uint256 value1 = oracle.getValueUSD(address(_getALMToken1()), total1);
        return ((value0 + value1) * almShares) / almSupply;
    }

    /// @notice Current collateral ratio for `borrower` in WAD.
    ///         Returns `type(uint256).max` when the position has no debt.
    /// @param borrower  Address to query.
    /// @return          Collateral ratio in WAD (e.g. 2e18 = 200%).
    function getCollateralRatio(address borrower) public view returns (uint256) {
        BorrowerPosition memory pos = positions[borrower];
        if (pos.debt == 0) return type(uint256).max;
        uint256 collValueUSD = collateralValueOf(borrower);
        uint256 debtValueUSD = ArcanumLib.stableToUSD(pos.debt, oracle.getPrice(address(stableAsset)), stableDecimals);
        return ArcanumLib.collateralRatio(collValueUSD, debtValueUSD);
    }

    /// @notice Stablecoins available to borrow (totalSupplied − totalBorrowed).
    /// @return  Available liquidity in native stable decimals.
    function availableLiquidity() public view returns (uint256) {
        uint256 accounting = totalSupplied - totalBorrowed;
        uint256 actual = stableAsset.balanceOf(address(this));
        return accounting < actual ? accounting : actual;
    }

    /// @notice Unclaimed stable fee yield for a supplier.
    /// @param supplier_  Address to query.
    /// @return           Claimable stable fee amount in native decimals.
    function pendingStableFees(address supplier_) external view returns (uint256) {
        return ArcanumLib.pendingFees(suppliedAmount[supplier_], accFeePerSupply, supplierFeeDebt[supplier_]);
    }

    /// @notice Unclaimed volatile fee yield for a supplier.
    /// @param supplier_  Address to query.
    /// @return           Claimable volatile fee amount in native decimals.
    function pendingVolatileFees(address supplier_) external view returns (uint256) {
        return ArcanumLib.pendingFees(suppliedAmount[supplier_], accVolatileFeePerSupply, supplierVolatileFeeDebt[supplier_]);
    }

    // ═══════════════════════════════════════════════════════════
    //                    INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════════

    /// @dev Claim and transfer any pending fees (both tokens) to `supplier_`.
    ///      Must be called before any balance mutation to keep accounting consistent.
    ///      Caps at actual fee balance to prevent rounding-induced insolvency.
    function _claimFees(address supplier_) internal {
        // Claim stable fees
        uint256 stablePending = ArcanumLib.pendingFees(suppliedAmount[supplier_], accFeePerSupply, supplierFeeDebt[supplier_]);
        if (stablePending > 0) {
            // Fix #1: rearranged arithmetic to avoid intermediate underflow
            // feeBalance = balance + totalBorrowed - totalSupplied
            uint256 balance = stableAsset.balanceOf(address(this));
            uint256 feeBalance = balance + totalBorrowed > totalSupplied ? balance + totalBorrowed - totalSupplied : 0;
            if (stablePending > feeBalance) stablePending = feeBalance;
            if (stablePending > 0) {
                totalFeesClaimed += stablePending;
                stableAsset.safeTransfer(supplier_, stablePending);
                emit StableFeesClaimed(supplier_, stablePending);
            }
        }

        // Claim volatile fees
        if (address(volatileAsset) != address(0)) {
            uint256 volatilePending = ArcanumLib.pendingFees(suppliedAmount[supplier_], accVolatileFeePerSupply, supplierVolatileFeeDebt[supplier_]);
            if (volatilePending > 0) {
                uint256 volatileBalance = volatileAsset.balanceOf(address(this));
                uint256 volatileFeePool = totalVolatileFeesReceived > totalVolatileFeesClaimed ? totalVolatileFeesReceived - totalVolatileFeesClaimed : 0;
                if (volatilePending > volatileFeePool) volatilePending = volatileFeePool;
                if (volatilePending > volatileBalance) volatilePending = volatileBalance;
                if (volatilePending > 0) {
                    totalVolatileFeesClaimed += volatilePending;
                    volatileAsset.safeTransfer(supplier_, volatilePending);
                    emit VolatileFeesClaimed(supplier_, volatilePending);
                }
            }
        }

        _syncFeeDebt(supplier_);
    }

    /// @dev Update both fee debt snapshots for a supplier after any balance change or claim.
    function _syncFeeDebt(address supplier_) internal {
        supplierFeeDebt[supplier_] = ArcanumLib.newFeeDebt(suppliedAmount[supplier_], accFeePerSupply);
        supplierVolatileFeeDebt[supplier_] = ArcanumLib.newFeeDebt(suppliedAmount[supplier_], accVolatileFeePerSupply);
    }

    /// @dev Fetch the ALM pool's current total token amounts via staticcall.
    function _getALMTotalAmounts() internal view returns (uint256, uint256) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("getTotalAmounts()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (uint256, uint256));
    }

    /// @dev Fetch the ALM's token0 address via staticcall.
    function _getALMToken0() internal view returns (address) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("token0()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (address));
    }

    /// @dev Fetch the ALM's token1 address via staticcall.
    function _getALMToken1() internal view returns (address) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("token1()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (address));
    }
}
