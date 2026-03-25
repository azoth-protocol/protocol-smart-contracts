// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { IAzothVault } from "./interfaces/IAzothVault.sol";
import { IAzothOracle } from "./interfaces/IAzothOracle.sol";
import { AzothALM } from "./AzothALM.sol";
import { AzothCDP } from "./AzothCDP.sol";
import { AzothErrors } from "./libraries/AzothErrors.sol";

/// @title AzothVault -- ERC4626 Leveraged Yield Vault
/// @notice Accepts single-asset deposits (e.g., WETH), orchestrates leveraged LP via ALM + CDP.
/// @dev Inherits ERC4626: deposit/mint/withdraw/redeem + preview/max/convert all work natively.
///      The underlying asset() is the volatile token (WETH). totalAssets() returns equity in WETH terms.
contract AzothVault is IAzothVault, ERC4626Upgradeable, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;

    IERC20 public stableAsset;
    AzothALM public alm;
    AzothCDP public cdp;
    IAzothOracle public oracle;
    uint8 public stableDecimals;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _volatileAsset,
        address _stableAsset,
        address _alm,
        address _cdp,
        address _oracle,
        uint8, /* _volatileDecimals — auto-detected by ERC4626 */
        uint8 _stableDecimals,
        address _owner
    ) external initializer {
        __ERC4626_init(IERC20(_volatileAsset));
        __ERC20_init("Azoth Vault", "azVault");
        __Ownable_init(_owner);

        stableAsset = IERC20(_stableAsset);
        alm = AzothALM(_alm);
        cdp = AzothCDP(_cdp);
        oracle = IAzothOracle(_oracle);
        stableDecimals = _stableDecimals;
        // _volatileDecimals is auto-detected by ERC4626 from the asset
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                     ERC4626 OVERRIDES
    // ═══════════════════════════════════════════════════════════

    /// @notice Total vault equity denominated in the volatile asset (e.g., WETH).
    /// This drives all ERC4626 share math: previewDeposit, previewRedeem, convertToShares, etc.
    function totalAssets() public view override returns (uint256) {
        uint256 equityUSD = _totalEquityUSD();
        if (equityUSD == 0) return 0;
        uint256 volatilePrice = oracle.getPrice(asset());
        return (equityUSD * (10 ** _assetDecimals())) / volatilePrice;
    }

    /// @notice Max deposit limited by CDP available liquidity.
    function maxDeposit(address) public view override returns (uint256) {
        uint256 available = cdp.availableLiquidity();
        if (available == 0) return 0;
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 availableUSD = (available * stablePrice) / (10 ** stableDecimals);
        return (availableUSD * (10 ** _assetDecimals())) / volatilePrice;
    }

    /// @notice Max mint limited by CDP available liquidity.
    function maxMint(address receiver) public view override returns (uint256) {
        return previewDeposit(maxDeposit(receiver));
    }

    /// @dev Override deposit to add reentrancy guard.
    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256) {
        return super.deposit(assets, receiver);
    }

    /// @dev Override mint to add reentrancy guard.
    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256) {
        return super.mint(shares, receiver);
    }

    /// @dev Override withdraw to add reentrancy guard.
    function withdraw(uint256 assets, address receiver, address owner_) public override nonReentrant returns (uint256) {
        return super.withdraw(assets, receiver, owner_);
    }

    /// @dev Override redeem to add reentrancy guard.
    function redeem(uint256 shares, address receiver, address owner_) public override nonReentrant returns (uint256) {
        return super.redeem(shares, receiver, owner_);
    }

    /// @dev Core deposit logic: pull WETH -> borrow USDC -> deposit ALM -> post collateral.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (assets == 0) revert AzothErrors.ZeroAmount();

        // Pull WETH from caller
        SafeERC20.safeTransferFrom(IERC20(asset()), caller, address(this), assets);

        // Borrow stables from CDP
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stableToBorrow = _toStableAmount(assets, volatilePrice);
        if (cdp.availableLiquidity() < stableToBorrow) revert AzothErrors.InsufficientLiquidity();
        cdp.borrow(stableToBorrow);

        // Deposit into ALM
        (uint256 amt0, uint256 amt1) = _sortAmounts(assets, stableToBorrow);
        IERC20(asset()).forceApprove(address(alm), assets);
        stableAsset.forceApprove(address(alm), stableToBorrow);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        // Post ALM shares as collateral
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        _mint(receiver, shares);
        emit Deposit(caller, receiver, assets, shares);
    }

    /// @dev Core withdraw logic: burn shares -> unwind ALM -> repay debt -> return tokens.
    function _withdraw(address caller, address receiver, address owner_, uint256 assets, uint256 shares) internal override {
        if (caller != owner_) {
            _spendAllowance(owner_, caller, shares);
        }

        uint256 supply = totalSupply();
        _burn(owner_, shares);

        // Calculate proportional ALM shares and debt to unwind
        uint256 shareRatio = (shares * WAD) / supply;
        uint256 almSharesToRedeem = (cdp.collateralOf(address(this)) * shareRatio) / WAD;
        uint256 debtToRepay = (cdp.debtOf(address(this)) * shareRatio) / WAD;

        // Withdraw ALM collateral from CDP
        cdp.withdrawCollateral(almSharesToRedeem);

        // Redeem ALM shares for tokens
        (uint256 out0, uint256 out1) = alm.withdraw(almSharesToRedeem, 0, 0, address(this));
        (uint256 volatileOut, uint256 stableOut) = _unsortAmounts(out0, out1);

        // Repay proportional debt
        if (debtToRepay > 0) {
            uint256 repayAmount = Math.min(stableOut, debtToRepay);
            stableAsset.forceApprove(address(cdp), repayAmount);
            cdp.repay(repayAmount);
            stableOut -= repayAmount;
        }

        // Transfer tokens to receiver
        if (volatileOut > 0) SafeERC20.safeTransfer(IERC20(asset()), receiver, volatileOut);
        if (stableOut > 0) stableAsset.safeTransfer(receiver, stableOut);

        emit Withdraw(caller, receiver, owner_, assets, shares);
    }

    // ═══════════════════════════════════════════════════════════
    //                     CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @notice Add more volatile as collateral -- improves CR.
    function addCollateral(uint256 volatileAmount) external nonReentrant returns (uint256 shares) {
        if (volatileAmount == 0) revert AzothErrors.ZeroAmount();
        SafeERC20.safeTransferFrom(IERC20(asset()), msg.sender, address(this), volatileAmount);

        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 stableNeeded = _toStableAmount(volatileAmount, volatilePrice);
        uint256 stableToUse = Math.min(stableNeeded, cdp.availableLiquidity());

        if (stableToUse > 0) cdp.borrow(stableToUse);

        (uint256 amt0, uint256 amt1) = _sortAmounts(volatileAmount, stableToUse);
        IERC20(asset()).forceApprove(address(alm), volatileAmount);
        if (stableToUse > 0) stableAsset.forceApprove(address(alm), stableToUse);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Repay borrowed stable if leftover exists
        if (stableToUse > 0) {
            uint256 stableBalance = stableAsset.balanceOf(address(this));
            if (stableBalance > 0) {
                uint256 repayAmt = Math.min(stableBalance, stableToUse);
                stableAsset.forceApprove(address(cdp), repayAmt);
                cdp.repay(repayAmt);
            }
        }

        shares = previewDeposit(volatileAmount);
        _mint(msg.sender, shares);
        emit CollateralAdded(msg.sender, volatileAmount, shares);
    }

    /// @notice Repay vault debt with stablecoins -- improves CR. Mints shares.
    function repayDebt(uint256 stableAmount) external nonReentrant returns (uint256 shares) {
        if (stableAmount == 0) revert AzothErrors.ZeroAmount();
        uint256 currentDebt = cdp.debtOf(address(this));
        if (currentDebt == 0) revert AzothErrors.NoDebt();

        uint256 repayAmount = Math.min(stableAmount, currentDebt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        stableAsset.forceApprove(address(cdp), repayAmount);
        cdp.repay(repayAmount);

        // Mint shares proportional to value added
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 repaidValueUSD = (repayAmount * stablePrice) / (10 ** stableDecimals);
        uint256 volatilePrice = oracle.getPrice(asset());
        uint256 equivVolatile = (repaidValueUSD * (10 ** _assetDecimals())) / volatilePrice;
        shares = previewDeposit(equivVolatile);
        _mint(msg.sender, shares);

        emit DebtRepaid(msg.sender, repayAmount, shares);
    }

    // ═══════════════════════════════════════════════════════════
    //                         VIEWS
    // ═══════════════════════════════════════════════════════════

    function getCollateralRatio() public view returns (uint256) {
        return cdp.getCollateralRatio(address(this));
    }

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

    function totalEquityUSD() external view returns (uint256) {
        return _totalEquityUSD();
    }

    // ═══════════════════════════════════════════════════════════
    //                       INTERNALS
    // ═══════════════════════════════════════════════════════════

    function _totalEquityUSD() internal view returns (uint256) {
        uint256 collValueUSD = cdp.collateralValueOf(address(this));
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 debtValueUSD = (cdp.debtOf(address(this)) * stablePrice) / (10 ** stableDecimals);
        return collValueUSD > debtValueUSD ? collValueUSD - debtValueUSD : 0;
    }

    function _assetDecimals() internal view returns (uint8) {
        return decimals(); // ERC4626 decimals = asset decimals + offset (0)
    }

    function _toStableAmount(uint256 volatileAmount, uint256 volatilePrice) internal view returns (uint256) {
        uint256 usdValue = (volatileAmount * volatilePrice) / (10 ** _assetDecimals());
        return (usdValue * (10 ** stableDecimals)) / WAD;
    }

    function _sortAmounts(uint256 volatileAmt, uint256 stableAmt) internal view returns (uint256 amt0, uint256 amt1) {
        if (asset() == alm.token0()) {
            return (volatileAmt, stableAmt);
        } else {
            return (stableAmt, volatileAmt);
        }
    }

    function _unsortAmounts(uint256 amt0, uint256 amt1) internal view returns (uint256 volatileAmt, uint256 stableAmt) {
        if (asset() == alm.token0()) {
            return (amt0, amt1);
        } else {
            return (amt1, amt0);
        }
    }
}
