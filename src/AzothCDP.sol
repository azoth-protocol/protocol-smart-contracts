// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IAzothCDP } from "./interfaces/IAzothCDP.sol";
import { IAzothOracle } from "./interfaces/IAzothOracle.sol";
import { AzothErrors } from "./libraries/AzothErrors.sol";

/// @title AzothCDP — Collateralized Debt Position / Lending Pool
/// @notice Two-sided pool: stablecoin suppliers earn yield, AzothVault borrows against ALM LP collateral.
contract AzothCDP is IAzothCDP, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;
    uint256 constant LIQUIDATION_BONUS = 500; // 5% in BP
    uint256 constant BP = 10000;

    // ═══════════════════════ STORAGE ═══════════════════════

    IERC20 public stableAsset;
    IERC20 public almToken;
    IAzothOracle public oracle;
    uint8 public stableDecimals;

    // Supply side
    mapping(address => uint256) public suppliedAmount;
    uint256 public totalSupplied;
    uint256 public totalBorrowed;
    uint256 public accFeePerSupply; // Accumulated fees per supply unit (WAD)
    mapping(address => uint256) public supplierFeeDebt;

    // Borrow side
    mapping(address => BorrowerPosition) public positions;

    // Config
    uint256 public liquidationCR; // e.g., 1.3e18 = 130%
    mapping(address => bool) public authorizedBorrowers;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _stableAsset, address _almToken, address _oracle, uint8 _stableDecimals, uint256 _liquidationCR, address _owner)
        external
        initializer
    {
        __Ownable_init(_owner);
        stableAsset = IERC20(_stableAsset);
        almToken = IERC20(_almToken);
        oracle = IAzothOracle(_oracle);
        stableDecimals = _stableDecimals;
        liquidationCR = _liquidationCR;
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════ MODIFIERS ═══════════════════════

    modifier onlyAuthorizedBorrower() {
        if (!authorizedBorrowers[msg.sender]) revert AzothErrors.NotAuthorized();
        _;
    }

    // ═══════════════════════ ADMIN ═══════════════════════

    function setAuthorizedBorrower(address borrower, bool status) external onlyOwner {
        authorizedBorrowers[borrower] = status;
    }

    function setLiquidationCR(uint256 _liquidationCR) external onlyOwner {
        liquidationCR = _liquidationCR;
    }

    // ═══════════════════════ SUPPLY SIDE ═══════════════════════

    function supply(uint256 amount) external nonReentrant {
        _claimFees(msg.sender);
        stableAsset.safeTransferFrom(msg.sender, address(this), amount);
        suppliedAmount[msg.sender] += amount;
        totalSupplied += amount;
        supplierFeeDebt[msg.sender] = (suppliedAmount[msg.sender] * accFeePerSupply) / WAD;
        emit Supplied(msg.sender, amount);
    }

    function withdrawSupply(uint256 amount) external nonReentrant {
        _claimFees(msg.sender);
        if (suppliedAmount[msg.sender] < amount) revert AzothErrors.InsufficientSupply();
        if (availableLiquidity() < amount) revert AzothErrors.InsufficientLiquidity();
        suppliedAmount[msg.sender] -= amount;
        totalSupplied -= amount;
        supplierFeeDebt[msg.sender] = (suppliedAmount[msg.sender] * accFeePerSupply) / WAD;
        stableAsset.safeTransfer(msg.sender, amount);
        emit SupplyWithdrawn(msg.sender, amount);
    }

    function claimFees() external nonReentrant {
        _claimFees(msg.sender);
        supplierFeeDebt[msg.sender] = (suppliedAmount[msg.sender] * accFeePerSupply) / WAD;
    }

    function _claimFees(address supplier_) internal {
        if (suppliedAmount[supplier_] == 0) return;
        uint256 pending_ = (suppliedAmount[supplier_] * accFeePerSupply) / WAD - supplierFeeDebt[supplier_];
        if (pending_ > 0) {
            stableAsset.safeTransfer(supplier_, pending_);
            emit FeesClaimed(supplier_, pending_);
        }
    }

    // ═══════════════════════ BORROW SIDE ═══════════════════════

    function borrow(uint256 amount) external onlyAuthorizedBorrower nonReentrant {
        if (availableLiquidity() < amount) revert AzothErrors.InsufficientLiquidity();
        positions[msg.sender].debt += amount;
        totalBorrowed += amount;
        stableAsset.safeTransfer(msg.sender, amount);
        emit Borrowed(msg.sender, amount);
    }

    function repay(uint256 amount) external nonReentrant {
        BorrowerPosition storage pos = positions[msg.sender];
        uint256 repayAmount = Math.min(amount, pos.debt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        pos.debt -= repayAmount;
        totalBorrowed -= repayAmount;
        emit Repaid(msg.sender, repayAmount);
    }

    function postCollateral(uint256 almShares) external onlyAuthorizedBorrower nonReentrant {
        almToken.safeTransferFrom(msg.sender, address(this), almShares);
        positions[msg.sender].collateral += almShares;
        emit CollateralPosted(msg.sender, almShares);
    }

    function withdrawCollateral(uint256 almShares) external nonReentrant {
        BorrowerPosition storage pos = positions[msg.sender];
        if (pos.collateral < almShares) revert AzothErrors.InsufficientCollateral();
        pos.collateral -= almShares;
        // Authorized borrowers (AzothVault) manage CR atomically in their own logic.
        // External users still get the CR check.
        if (pos.debt > 0 && !authorizedBorrowers[msg.sender]) {
            if (getCollateralRatio(msg.sender) < liquidationCR) revert AzothErrors.CRTooLow();
        }
        almToken.safeTransfer(msg.sender, almShares);
        emit CollateralWithdrawn(msg.sender, almShares);
    }

    // ═══════════════════════ FEE DISTRIBUTION ═══════════════════════

    /// @notice Called by anyone to account for stable fees received from ALM.
    function notifyFees(uint256 amount) external {
        if (amount > 0 && totalSupplied > 0) {
            accFeePerSupply += (amount * WAD) / totalSupplied;
        }
    }

    // ═══════════════════════ LIQUIDATION ═══════════════════════

    function liquidate(address borrower, uint256 debtToRepay) external nonReentrant {
        BorrowerPosition storage pos = positions[borrower];
        if (getCollateralRatio(borrower) >= liquidationCR) revert AzothErrors.PositionHealthy();
        if (debtToRepay > pos.debt) revert AzothErrors.ExceedsDebt();

        uint256 debtValueUSD = _stableToUSD(debtToRepay);
        uint256 seizeValueUSD = debtValueUSD + (debtValueUSD * LIQUIDATION_BONUS) / BP;

        // Calculate ALM shares to seize
        uint256 totalCollValueUSD = collateralValueOf(borrower);
        uint256 almSharesToSeize = (seizeValueUSD * pos.collateral) / totalCollValueUSD;
        almSharesToSeize = Math.min(almSharesToSeize, pos.collateral);

        // Execute
        stableAsset.safeTransferFrom(msg.sender, address(this), debtToRepay);
        pos.debt -= debtToRepay;
        totalBorrowed -= debtToRepay;
        pos.collateral -= almSharesToSeize;
        almToken.safeTransfer(msg.sender, almSharesToSeize);

        emit Liquidated(borrower, msg.sender, debtToRepay, almSharesToSeize);
    }

    // ═══════════════════════ VIEWS ═══════════════════════

    function debtOf(address borrower) external view returns (uint256) {
        return positions[borrower].debt;
    }

    function collateralOf(address borrower) external view returns (uint256) {
        return positions[borrower].collateral;
    }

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

    function getCollateralRatio(address borrower) public view returns (uint256) {
        BorrowerPosition memory pos = positions[borrower];
        if (pos.debt == 0) return type(uint256).max;
        uint256 collValueUSD = collateralValueOf(borrower);
        uint256 debtValueUSD = _stableToUSD(pos.debt);
        return (collValueUSD * WAD) / debtValueUSD;
    }

    function availableLiquidity() public view returns (uint256) {
        return totalSupplied - totalBorrowed;
    }

    function pendingFees(address supplier_) external view returns (uint256) {
        if (suppliedAmount[supplier_] == 0) return 0;
        return (suppliedAmount[supplier_] * accFeePerSupply) / WAD - supplierFeeDebt[supplier_];
    }

    // ═══════════════════════ INTERNAL HELPERS ═══════════════════════

    function _stableToUSD(uint256 amount) internal view returns (uint256) {
        uint256 price = oracle.getPrice(address(stableAsset));
        return (amount * price) / (10 ** stableDecimals);
    }

    function _getALMTotalAmounts() internal view returns (uint256, uint256) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("getTotalAmounts()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (uint256, uint256));
    }

    function _getALMToken0() internal view returns (address) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("token0()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (address));
    }

    function _getALMToken1() internal view returns (address) {
        (bool success, bytes memory data) = address(almToken).staticcall(abi.encodeWithSignature("token1()"));
        if (!success) revert AzothErrors.ALMCallFailed();
        return abi.decode(data, (address));
    }
}
