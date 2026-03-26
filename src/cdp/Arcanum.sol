// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IArcanum } from "../interfaces/IArcanum.sol";
import { IPythia } from "../interfaces/IPythia.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";
import { ArcanumLib } from "./ArcanumLib.sol";

/// @title Arcanum — Collateralized Debt Position / Lending Pool
/// @notice Two-sided lending pool:
///           • Stablecoin suppliers earn pro-rata yield from ALM trading fees.
///           • Athanor (authorized borrower) borrows stables against ALM LP collateral.
///         Liquidations are permissionless — any address may repay an undercollateralized
///         position and receive the seized ALM shares plus a bonus.
/// @dev    UUPS upgradeable. Pure math is delegated to ArcanumLib.
contract Arcanum is IArcanum, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;
    uint256 constant LIQUIDATION_BONUS = 500; // 5% in basis points
    uint256 constant BP = 10_000;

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

    /// @notice Global accumulated fee per unit of supply (WAD-scaled).
    ///         Increases monotonically as fees are notified via `notifyFees`.
    uint256 public accFeePerSupply;

    /// @notice Per-supplier fee checkpoint; prevents double-claiming.
    mapping(address => uint256) public supplierFeeDebt;

    // Borrow side ─────────────────────────────────────────────

    /// @notice Outstanding borrow positions keyed by borrower address.
    mapping(address => BorrowerPosition) public positions;

    // Config ──────────────────────────────────────────────────

    /// @notice Minimum collateral ratio before a position can be liquidated (WAD).
    ///         E.g. 1.3e18 means the position must exceed 130% CR or be at liquidation risk.
    uint256 public liquidationCR;

    /// @notice Addresses permitted to call `borrow` and `postCollateral`.
    mapping(address => bool) public authorizedBorrowers;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the CDP pool.
    /// @param _stableAsset   Stablecoin address (e.g. USDC on Arbitrum).
    /// @param _almToken      ALM LP token used as collateral.
    /// @param _oracle        Price oracle for valuing ALM collateral.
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

    /// @notice Update the minimum collateral ratio that protects a position from liquidation.
    /// @param _liquidationCR New CR floor in WAD (e.g. 1.3e18).
    function setLiquidationCR(uint256 _liquidationCR) external onlyOwner {
        liquidationCR = _liquidationCR;
    }

    // ═══════════════════════════════════════════════════════════
    //                       SUPPLY SIDE
    // ═══════════════════════════════════════════════════════════

    /// @notice Deposit stablecoins to earn a share of ALM trading fees.
    ///         Any pending fees are claimed before the balance is updated.
    /// @param amount  Stable token amount to deposit (native decimals).
    function supply(uint256 amount) external nonReentrant {
        _claimFees(msg.sender);
        stableAsset.safeTransferFrom(msg.sender, address(this), amount);
        suppliedAmount[msg.sender] += amount;
        totalSupplied += amount;
        supplierFeeDebt[msg.sender] = ArcanumLib.newFeeDebt(suppliedAmount[msg.sender], accFeePerSupply);
        emit Supplied(msg.sender, amount);
    }

    /// @notice Withdraw previously supplied stablecoins.
    ///         Pending fees are claimed first. Reverts if insufficient liquidity is available.
    /// @param amount  Stable token amount to withdraw (native decimals).
    function withdrawSupply(uint256 amount) external nonReentrant {
        _claimFees(msg.sender);
        if (suppliedAmount[msg.sender] < amount) revert AzothErrors.InsufficientSupply();
        if (availableLiquidity() < amount) revert AzothErrors.InsufficientLiquidity();
        suppliedAmount[msg.sender] -= amount;
        totalSupplied -= amount;
        supplierFeeDebt[msg.sender] = ArcanumLib.newFeeDebt(suppliedAmount[msg.sender], accFeePerSupply);
        stableAsset.safeTransfer(msg.sender, amount);
        emit SupplyWithdrawn(msg.sender, amount);
    }

    /// @notice Claim all accumulated trading-fee yield for the caller.
    ///         Updates the fee-debt snapshot to prevent future double-claiming.
    function claimFees() external nonReentrant {
        _claimFees(msg.sender);
        supplierFeeDebt[msg.sender] = ArcanumLib.newFeeDebt(suppliedAmount[msg.sender], accFeePerSupply);
    }

    // ═══════════════════════════════════════════════════════════
    //                       BORROW SIDE
    // ═══════════════════════════════════════════════════════════

    /// @notice Borrow stablecoins against posted ALM LP collateral.
    ///         Only authorized borrowers (Athanor) may call this.
    /// @param amount  Stable amount to borrow (native decimals).
    function borrow(uint256 amount) external onlyAuthorizedBorrower nonReentrant {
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
    ///         For authorized borrowers (Athanor), the CR check is skipped because
    ///         the vault manages collateral atomically in a single atomic transaction.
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

    // ═══════════════════════════════════════════════════════════
    //                     FEE DISTRIBUTION
    // ═══════════════════════════════════════════════════════════

    /// @notice Credit new fee income to the accumulated-fee-per-supply accumulator.
    ///         Called by ALM when it transfers its CDP fee share after a rebalance.
    ///         No-op if `totalSupplied` is zero (no suppliers to distribute to).
    /// @param amount  Stable fee amount received (native decimals).
    function notifyFees(uint256 amount) external {
        if (amount > 0 && totalSupplied > 0) {
            accFeePerSupply += (amount * WAD) / totalSupplied;
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                       LIQUIDATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Liquidate an undercollateralized borrow position.
    ///         The caller repays `debtToRepay` stables and receives ALM shares worth
    ///         the repaid value plus a 5% liquidation bonus.
    /// @param borrower    Address of the undercollateralized position owner.
    /// @param debtToRepay Stable amount to repay on behalf of the borrower (native decimals).
    function liquidate(address borrower, uint256 debtToRepay) external nonReentrant {
        BorrowerPosition storage pos = positions[borrower];
        if (getCollateralRatio(borrower) >= liquidationCR) revert AzothErrors.PositionHealthy();
        if (debtToRepay > pos.debt) revert AzothErrors.ExceedsDebt();

        uint256 debtValueUSD = ArcanumLib.stableToUSD(debtToRepay, oracle.getPrice(address(stableAsset)), stableDecimals);
        uint256 totalCollValueUSD = collateralValueOf(borrower);

        uint256 almSharesToSeize = ArcanumLib.calcSeizeAmount(debtToRepay, debtValueUSD, totalCollValueUSD, pos.collateral, LIQUIDATION_BONUS, BP);

        stableAsset.safeTransferFrom(msg.sender, address(this), debtToRepay);
        pos.debt -= debtToRepay;
        totalBorrowed -= debtToRepay;
        pos.collateral -= almSharesToSeize;
        almToken.safeTransfer(msg.sender, almSharesToSeize);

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
        return totalSupplied - totalBorrowed;
    }

    /// @notice Unclaimed fee yield for a supplier.
    /// @param supplier_  Address to query.
    /// @return           Claimable fee amount in native stable decimals.
    function pendingFees(address supplier_) external view returns (uint256) {
        return ArcanumLib.pendingFees(suppliedAmount[supplier_], accFeePerSupply, supplierFeeDebt[supplier_]);
    }

    // ═══════════════════════════════════════════════════════════
    //                    INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════════

    /// @dev Claim and transfer any pending fees to `supplier_`.
    ///      Must be called before any balance mutation to keep accounting consistent.
    function _claimFees(address supplier_) internal {
        uint256 pending_ = ArcanumLib.pendingFees(suppliedAmount[supplier_], accFeePerSupply, supplierFeeDebt[supplier_]);
        if (pending_ > 0) {
            stableAsset.safeTransfer(supplier_, pending_);
            emit FeesClaimed(supplier_, pending_);
        }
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
