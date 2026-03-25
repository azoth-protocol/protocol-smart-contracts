// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { ERC20Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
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

/// @title AzothVault — User-Facing Deposit Vault
/// @notice Accepts single-asset deposits (e.g., WETH), orchestrates leveraged LP via ALM + CDP.
contract AzothVault is IAzothVault, ERC20Upgradeable, OwnableUpgradeable, ReentrancyGuard, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    uint256 constant WAD = 1e18;

    IERC20 public volatileAsset;
    IERC20 public stableAsset;
    AzothALM public alm;
    AzothCDP public cdp;
    IAzothOracle public oracle;

    uint8 public volatileDecimals;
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
        uint8 _volatileDecimals,
        uint8 _stableDecimals,
        address _owner
    ) external initializer {
        __ERC20_init("Azoth Vault", "azVault");
        __Ownable_init(_owner);

        volatileAsset = IERC20(_volatileAsset);
        stableAsset = IERC20(_stableAsset);
        alm = AzothALM(_alm);
        cdp = AzothCDP(_cdp);
        oracle = IAzothOracle(_oracle);
        volatileDecimals = _volatileDecimals;
        stableDecimals = _stableDecimals;
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════ DEPOSIT ═══════════════════════

    /// @notice Deposit volatile asset → borrow stable → deploy into ALM → post collateral.
    function deposit(uint256 assets, address receiver) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert AzothErrors.ZeroAmount();

        volatileAsset.safeTransferFrom(msg.sender, address(this), assets);

        // Calculate stable to borrow (= volatile value in USD → convert to stable amount)
        uint256 volatilePrice = oracle.getPrice(address(volatileAsset));
        uint256 stableToBorrow = _toStableAmount(assets, volatilePrice);
        if (cdp.availableLiquidity() < stableToBorrow) revert AzothErrors.InsufficientLiquidity();

        // Borrow stables from CDP
        cdp.borrow(stableToBorrow);

        // Sort tokens for ALM deposit (token0/token1 order)
        (uint256 amt0, uint256 amt1) = _sortAmounts(assets, stableToBorrow);

        // Deposit into ALM
        volatileAsset.forceApprove(address(alm), assets);
        stableAsset.forceApprove(address(alm), stableToBorrow);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        // Post ALM shares as collateral to CDP
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Mint vault shares proportional to value added
        shares = _sharesForValue(_toUSD(assets, volatilePrice, volatileDecimals));
        _mint(receiver, shares);

        emit Deposited(msg.sender, receiver, assets, shares);
    }

    // ═══════════════════════ WITHDRAW ═══════════════════════

    /// @notice Withdraw: repay proportional debt → withdraw collateral → redeem ALM → return tokens.
    function withdraw(uint256 shares, address receiver) external nonReentrant returns (uint256 assets) {
        if (shares == 0) revert AzothErrors.ZeroShares();
        uint256 supply = totalSupply();
        if (supply == 0) revert AzothErrors.ZeroAmount();

        _burn(msg.sender, shares);

        // Calculate proportional ALM shares and debt
        uint256 shareRatio = (shares * WAD) / supply;
        uint256 almSharesToRedeem = (cdp.collateralOf(address(this)) * shareRatio) / WAD;
        uint256 debtToRepay = (cdp.debtOf(address(this)) * shareRatio) / WAD;

        // Step 1: Withdraw collateral from CDP
        cdp.withdrawCollateral(almSharesToRedeem);

        // Step 2: Redeem ALM shares → get tokens
        (uint256 out0, uint256 out1) = alm.withdraw(almSharesToRedeem, 0, 0, address(this));
        (uint256 volatileOut, uint256 stableOut) = _unsortAmounts(out0, out1);

        // Step 3: Repay debt with the stables we got back
        if (debtToRepay > 0) {
            uint256 repayAmount = Math.min(stableOut, debtToRepay);
            stableAsset.forceApprove(address(cdp), repayAmount);
            cdp.repay(repayAmount);
            stableOut -= repayAmount;
        }

        // Step 4: Return remaining tokens to user
        if (volatileOut > 0) volatileAsset.safeTransfer(receiver, volatileOut);
        if (stableOut > 0) stableAsset.safeTransfer(receiver, stableOut);

        assets = volatileOut;
        emit Withdrawn(msg.sender, receiver, assets, shares);
    }

    // ═══════════════════════ CR MANAGEMENT ═══════════════════════

    /// @notice Add more volatile as collateral without borrowing — improves CR.
    function addCollateral(uint256 volatileAmount) external nonReentrant returns (uint256 shares) {
        if (volatileAmount == 0) revert AzothErrors.ZeroAmount();
        volatileAsset.safeTransferFrom(msg.sender, address(this), volatileAmount);

        // To deposit into ALM we need both tokens in proportion.
        uint256 volatilePrice = oracle.getPrice(address(volatileAsset));
        uint256 stableNeeded = _toStableAmount(volatileAmount, volatilePrice);

        // Only borrow if CDP has liquidity; otherwise deposit volatile-only
        uint256 stableToUse = Math.min(stableNeeded, cdp.availableLiquidity());
        if (stableToUse > 0) {
            cdp.borrow(stableToUse);
        }

        (uint256 amt0, uint256 amt1) = _sortAmounts(volatileAmount, stableToUse);
        volatileAsset.forceApprove(address(alm), volatileAmount);
        if (stableToUse > 0) stableAsset.forceApprove(address(alm), stableToUse);
        (uint256 almShares,,) = alm.deposit(amt0, amt1, 0, 0, address(this));

        // Post ALM shares as additional collateral
        IERC20(address(alm)).forceApprove(address(cdp), almShares);
        cdp.postCollateral(almShares);

        // Repay the stable we borrowed — net debt change is zero
        if (stableToUse > 0) {
            uint256 stableBalance = stableAsset.balanceOf(address(this));
            if (stableBalance > 0) {
                uint256 repayAmt = Math.min(stableBalance, stableToUse);
                stableAsset.forceApprove(address(cdp), repayAmt);
                cdp.repay(repayAmt);
            }
        }

        uint256 addedValueUSD = _toUSD(volatileAmount, volatilePrice, volatileDecimals);
        shares = _sharesForValue(addedValueUSD);
        _mint(msg.sender, shares);

        emit CollateralAdded(msg.sender, volatileAmount, shares);
    }

    /// @notice Repay vault debt with stablecoins — improves CR. Mints shares.
    function repayDebt(uint256 stableAmount) external nonReentrant returns (uint256 shares) {
        if (stableAmount == 0) revert AzothErrors.ZeroAmount();
        uint256 currentDebt = cdp.debtOf(address(this));
        if (currentDebt == 0) revert AzothErrors.NoDebt();

        uint256 repayAmount = Math.min(stableAmount, currentDebt);
        stableAsset.safeTransferFrom(msg.sender, address(this), repayAmount);
        stableAsset.forceApprove(address(cdp), repayAmount);
        cdp.repay(repayAmount);

        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 repaidValueUSD = _toUSD(repayAmount, stablePrice, stableDecimals);
        shares = _sharesForValue(repaidValueUSD);
        _mint(msg.sender, shares);

        emit DebtRepaid(msg.sender, repayAmount, shares);
    }

    // ═══════════════════════ VIEWS ═══════════════════════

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

        uint256 totalEquity = _totalEquityUSD();
        pos.equityUSD = (totalEquity * shareRatio) / WAD;
    }

    function totalEquityUSD() external view returns (uint256) {
        return _totalEquityUSD();
    }

    // ═══════════════════════ INTERNALS ═══════════════════════

    function _totalEquityUSD() internal view returns (uint256) {
        uint256 collValueUSD = cdp.collateralValueOf(address(this));
        uint256 stablePrice = oracle.getPrice(address(stableAsset));
        uint256 debtValueUSD = _toUSD(cdp.debtOf(address(this)), stablePrice, stableDecimals);
        return collValueUSD > debtValueUSD ? collValueUSD - debtValueUSD : 0;
    }

    function _sharesForValue(uint256 valueUSD) internal view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            uint256 volatilePrice = oracle.getPrice(address(volatileAsset));
            return _fromUSD(valueUSD, volatilePrice, volatileDecimals);
        }
        uint256 totalEquity = _totalEquityUSD();
        if (totalEquity == 0) return 0;
        return (valueUSD * supply) / totalEquity;
    }

    function _toStableAmount(uint256 volatileAmount, uint256 volatilePrice) internal view returns (uint256) {
        uint256 usdValue = (volatileAmount * volatilePrice) / (10 ** volatileDecimals);
        return (usdValue * (10 ** stableDecimals)) / WAD;
    }

    function _toUSD(uint256 amount, uint256 price, uint8 decimals) internal pure returns (uint256) {
        return (amount * price) / (10 ** decimals);
    }

    function _fromUSD(uint256 usdValue, uint256 price, uint8 decimals) internal pure returns (uint256) {
        return (usdValue * (10 ** decimals)) / price;
    }

    /// @dev Sort volatile/stable into token0/token1 order for the ALM pool.
    function _sortAmounts(uint256 volatileAmt, uint256 stableAmt) internal view returns (uint256 amt0, uint256 amt1) {
        if (address(volatileAsset) == alm.token0()) {
            return (volatileAmt, stableAmt);
        } else {
            return (stableAmt, volatileAmt);
        }
    }

    /// @dev Unsort token0/token1 back to volatile/stable.
    function _unsortAmounts(uint256 amt0, uint256 amt1) internal view returns (uint256 volatileAmt, uint256 stableAmt) {
        if (address(volatileAsset) == alm.token0()) {
            return (amt0, amt1);
        } else {
            return (amt1, amt0);
        }
    }
}
