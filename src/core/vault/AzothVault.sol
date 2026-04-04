// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { ReentrancyGuardUpgradeable } from "../../utils/ReentrancyGuardUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../interfaces/IAzothCDP.sol";
import { IAzothVault } from "../../interfaces/IAzothVault.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";
import { LendingAccounting } from "../lending/libs/LendingAccounting.sol";
import { console2 } from "forge-std/console2.sol";


contract AzothVault is Initializable, ERC4626Upgradeable, ReentrancyGuardUpgradeable, UUPSUpgradeable, PausableUpgradeable, IAzothVault {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error NotAdmin();
    error NotHub();
    error ZeroAmount();
    error SlippageShares();
    error SlippageVolatile();
    error InsufficientShares();
    error Underwater();
    error DirectDepositDisabled();
    error TwapDeviation();

    // ─── Constants ──────────────────────────────────────────────
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint32 private constant TWAP_WINDOW = 60; // 1 minute
    uint24 private constant MAX_TWAP_DEVIATION_BPS = 100; // 1%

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

    uint256[24] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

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
        // Seed lock = 10^(decimals - 6), e.g. 1e12 for 18-dec, 1 for 6-dec
        seedLock = p.decimalsVolatile > 6 ? 10 ** (p.decimalsVolatile - 6) : 1;
    }

    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != config.treasury()) revert NotAdmin();
    }

    // ─── Modifiers ──────────────────────────────────────────────

    modifier onlyHub() {
        if (msg.sender != config.hub()) revert NotHub();
        _;
    }

    // ─── TWAP Guard ─────────────────────────────────────────────

    /// @dev Reverts if spot price deviates > 1% from 1-minute TWAP.
    ///      Prevents flashloan-based pool manipulation attacks.
    function _checkTwapGuard(IUniswapV3Pool pool) internal view {
        (, int24 spotTick,,,,,) = pool.slot0();

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = TWAP_WINDOW;
        secondsAgos[1] = 0;

        try pool.observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            int56 twapDelta = tickCumulatives[1] - tickCumulatives[0];
            int24 twapTick = int24(twapDelta / int56(uint56(TWAP_WINDOW)));
            if (twapDelta < 0 && (twapDelta % int56(uint56(TWAP_WINDOW)) != 0)) twapTick--;

            int24 deviation = spotTick - twapTick;
            if (deviation < 0) deviation = -deviation;

            // 1% in tick space: ~100 ticks for a 0.05% fee tier pool
            // Use config's maxTwapDeviationTicks if set, otherwise use ~100 ticks
            int24 maxDeviation = config.maxTwapDeviationTicks();
            if (maxDeviation == 0) maxDeviation = 100;
            if (deviation > maxDeviation) revert TwapDeviation();
        } catch {
            // If observe fails (pool too young), skip the check
        }
    }

    // ─── Pool Price Helper ──────────────────────────────────────

    /// @dev Compute borrow amount using Uniswap pool price (sqrtPriceX96) instead of oracle.
    ///      This gives the exact ratio needed for balanced LP provision.
    function _borrowFromPoolPrice(IAzothConfig.PoolEntry memory p, uint256 volatileAmount) internal view returns (uint256 borrowStable) {
        (uint160 sqrtPriceX96,,,,,,) = IUniswapV3Pool(p.uniPool).slot0();
        uint256 sqrtPrice = uint256(sqrtPriceX96);

        // price = sqrtPriceX96^2 / 2^192 = token1_raw / token0_raw
        // For WETH(token0, 18 dec) / USDC(token1, 6 dec):
        //   price gives USDC_raw per WETH_raw, already accounting for decimal difference
        // borrowStable = volatileAmount * sqrtPrice^2 / 2^192
        borrowStable = FullMath.mulDiv(FullMath.mulDiv(volatileAmount, sqrtPrice, 1 << 96), sqrtPrice, 1 << 96);
    }

    // ─── Pre-deposit Rebalance ──────────────────────────────────

    /// @dev Passive rebalance is handled by the keeper bot externally.
    ///      Calling executeRebalance from depositFor caused issues with
    ///      reentrancy across contracts. Keepers ensure ranges are fresh.

    // ─── ERC4626 Overrides ──────────────────────────────────────

    function totalAssets() public view override(ERC4626Upgradeable, IAzothVault) returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 almPrice = _almPriceUSD(p);
        uint256 collateralUSD = totalCollateralALM * almPrice / 1e18;
        uint256 debtUSD = TokenMath.toUSD(totalDebtStable, stabPrice, decimalsStable);

        if (collateralUSD <= debtUSD) return 0;
        return TokenMath.fromUSD(collateralUSD - debtUSD, volPrice, decimalsVolatile);
    }

    function _deposit(address, address, uint256, uint256) internal pure override {
        revert DirectDepositDisabled();
    }

    function _withdraw(address, address, address, uint256, uint256) internal pure override {
        revert DirectDepositDisabled();
    }

    // ─── Hub-Only Operations ────────────────────────────────────

    function depositFor(address user, uint256 volatileAmount, uint256 minShares)
        external
        override
        onlyHub
        nonReentrant
        whenNotPaused
        returns (uint256 sharesMinted)
    {
        if (volatileAmount == 0) revert ZeroAmount();

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);

        // 1. TWAP guard — revert if spot vs 1-min TWAP diverges > 1%
        _checkTwapGuard(IUniswapV3Pool(p.uniPool));

        // 2. Compute borrow using pool price (not oracle) for exact LP ratio
        uint256 borrowStable = _borrowFromPoolPrice(p, volatileAmount);

        // 4. Borrow stable from CDP
        cdp.openDebt(address(this), borrowStable);

        // 5. Add liquidity to ALM (ALM handles deploying across wide/base/limit ranges)
        volatile.forceApprove(address(engine), volatileAmount);
        stable.forceApprove(address(engine), borrowStable);
        (uint256 almMinted,,) = engine.addLiquidity(volatileAmount, borrowStable, 0, 0, address(this));

        // 6. Lock ALM as collateral in CDP
        IERC20(address(engine)).forceApprove(address(cdp), almMinted);
        cdp.lockCollateral(address(this), almMinted);

        // 7. Snapshot supply and assets BEFORE state update to prevent dilution
        uint256 supply = totalSupply();
        uint256 assetsBefore = totalAssets();

        // 8. Update state
        totalCollateralALM += almMinted;
        totalDebtStable += borrowStable;
        totalDepositedVolatile += volatileAmount;

        // 9. Mint vault shares using pre-update snapshot
        if (supply == 0) {
            sharesMinted = volatileAmount - seedLock;
            _mint(DEAD, seedLock);
            _mint(user, sharesMinted);
        } else {
            sharesMinted = assetsBefore > 0 ? volatileAmount * supply / assetsBefore : volatileAmount;
            _mint(user, sharesMinted);
        }

        if (sharesMinted < minShares) revert SlippageShares();

        emit VaultDeposit(user, volatileAmount, borrowStable, almMinted, sharesMinted);
    }

    function withdrawFor(address user, uint256 shares, uint256 minVolatileOut) external override onlyHub nonReentrant returns (uint256 volatileOut) {
        if (shares == 0) revert ZeroAmount();
        if (balanceOf(user) < shares) revert InsufficientShares();

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);

        // TWAP guard
        _checkTwapGuard(IUniswapV3Pool(p.uniPool));

        uint256 supply = totalSupply();

        // Proportional amounts
        uint256 almToUnlock = totalCollateralALM * shares / supply;
        uint256 debtToRepay = totalDebtStable * shares / supply;
        uint256 volDeduction = totalDepositedVolatile * shares / supply;

        // Unlock ALM from CDP
        cdp.unlockCollateral(address(this), almToUnlock);

        // Remove liquidity from ALM
        IERC20(address(engine)).forceApprove(address(engine), almToUnlock);
        (uint256 gotA, uint256 gotB) = engine.removeLiquidity(almToUnlock, 0, 0, address(this));

        // Repay debt
        uint256 stableForDebt = gotB < debtToRepay ? gotB : debtToRepay;
        if (stableForDebt > 0) {
            stable.forceApprove(address(cdp), stableForDebt);
            cdp.settleDebt(address(this), stableForDebt);
        }

        // Update state
        totalCollateralALM -= almToUnlock;
        totalDebtStable -= stableForDebt;
        totalDepositedVolatile -= volDeduction;

        // Burn shares
        _burn(user, shares);

        // Transfer volatile to Hub (which forwards to user)
        volatileOut = gotA;
        if (volatileOut > 0) volatile.safeTransfer(msg.sender, volatileOut);

        // Transfer excess stable to user directly
        uint256 remainingStable = gotB > stableForDebt ? gotB - stableForDebt : 0;
        if (remainingStable > 0) stable.safeTransfer(user, remainingStable);

        if (volatileOut < minVolatileOut) revert SlippageVolatile();

        emit VaultWithdraw(user, shares, almToUnlock, stableForDebt, volatileOut);
    }

    function reduceFor(address user, uint256 shares, uint256 minVolatileOut) external override onlyHub nonReentrant returns (uint256 volatileOut) {
        if (shares == 0) revert ZeroAmount();
        if (balanceOf(user) < shares) revert InsufficientShares();
        if (shares == balanceOf(user)) revert ZeroAmount();

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        _checkTwapGuard(IUniswapV3Pool(p.uniPool));

        uint256 supply = totalSupply();
        uint256 almToUnlock = totalCollateralALM * shares / supply;
        uint256 debtToRepay = totalDebtStable * shares / supply;
        uint256 volDeduction = totalDepositedVolatile * shares / supply;

        cdp.unlockCollateral(address(this), almToUnlock);
        IERC20(address(engine)).forceApprove(address(engine), almToUnlock);
        (uint256 gotA, uint256 gotB) = engine.removeLiquidity(almToUnlock, 0, 0, address(this));

        uint256 stableForDebt = gotB < debtToRepay ? gotB : debtToRepay;
        if (stableForDebt > 0) {
            stable.forceApprove(address(cdp), stableForDebt);
            cdp.settleDebt(address(this), stableForDebt);
        }

        totalCollateralALM -= almToUnlock;
        totalDebtStable -= stableForDebt;
        totalDepositedVolatile -= volDeduction;

        _burn(user, shares);

        volatileOut = gotA;
        if (volatileOut > 0) volatile.safeTransfer(msg.sender, volatileOut);
        uint256 remainingStable = gotB > stableForDebt ? gotB - stableForDebt : 0;
        if (remainingStable > 0) stable.safeTransfer(user, remainingStable);

        if (volatileOut < minVolatileOut) revert SlippageVolatile();

        emit VaultWithdraw(user, shares, almToUnlock, stableForDebt, volatileOut);
    }

    function topUpFor(address, uint256 volatileAmount, uint256 stableAmount) external override onlyHub nonReentrant whenNotPaused returns (uint256 almMinted) {
        if (volatileAmount == 0 && stableAmount == 0) revert ZeroAmount();

        volatile.forceApprove(address(engine), volatileAmount);
        stable.forceApprove(address(engine), stableAmount);
        (almMinted,,) = engine.addLiquidity(volatileAmount, stableAmount, 0, 0, address(this));

        IERC20(address(engine)).forceApprove(address(cdp), almMinted);
        cdp.lockCollateral(address(this), almMinted);

        totalCollateralALM += almMinted;
    }

    function payDownFor(address, uint256 stableAmount) external override onlyHub nonReentrant {
        if (stableAmount == 0) revert ZeroAmount();

        stable.forceApprove(address(cdp), stableAmount);
        cdp.settleDebt(address(this), stableAmount);

        totalDebtStable -= stableAmount > totalDebtStable ? totalDebtStable : stableAmount;
    }

    function liquidateFor(address, address liquidator, uint256 repayAmount) external override onlyHub nonReentrant returns (uint256 almSeized) {
        stable.forceApprove(address(cdp), repayAmount);
        uint256 stableBefore = stable.balanceOf(address(this));
        almSeized = cdp.seize(address(this), repayAmount);
        uint256 actualRepaid = stableBefore - stable.balanceOf(address(this));

        totalCollateralALM -= almSeized > totalCollateralALM ? totalCollateralALM : almSeized;
        totalDebtStable -= actualRepaid > totalDebtStable ? totalDebtStable : actualRepaid;

        // Transfer seized ALM to liquidator
        IERC20(address(engine)).safeTransfer(liquidator, almSeized);

        // Refund excess USDC to liquidator
        uint256 excess = stable.balanceOf(address(this));
        if (excess > 0) stable.safeTransfer(liquidator, excess);
    }

    // ─── View Functions ─────────────────────────────────────────

    function sharePrice() external view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 1e18;
        return totalAssets() * 1e18 / supply;
    }

    function previewDeposit(uint256 volatileAmount) public view override(ERC4626Upgradeable, IAzothVault) returns (uint256 shares) {
        uint256 supply = totalSupply();
        if (supply == 0) return volatileAmount > seedLock ? volatileAmount - seedLock : 0;
        uint256 assets = totalAssets();
        if (assets == 0) return volatileAmount;
        return volatileAmount * supply / assets;
    }

    function previewWithdraw(uint256 shares) public view override(ERC4626Upgradeable, IAzothVault) returns (uint256 volatileOut) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        uint256 assets = totalAssets();
        return assets * shares / supply;
    }

    function healthFactor() external view override returns (uint256) {
        if (totalDebtStable == 0) return type(uint256).max;

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        uint256 almPrice = _almPriceUSD(p);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint24 liqThreshold = config.liquidationThresholdBps();

        return LendingAccounting.computeHealthFactor(totalCollateralALM, almPrice, totalDebtStable, stabPrice, decimalsStable, liqThreshold);
    }

    // ─── Internal ───────────────────────────────────────────────

    function _almPriceUSD(IAzothConfig.PoolEntry memory p) internal view returns (uint256) {
        uint256 supply = IERC20(address(engine)).totalSupply();
        if (supply == 0) return PriceFetcher.readUSD(p.feedVolatile);

        // Use totalHoldingsWithFees to include unclaimed Uniswap V3 fees in pricing
        (uint256 holdA, uint256 holdB) = engine.totalHoldingsWithFees();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 valueA = TokenMath.normalize(holdA, p.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdB, p.decimalsStable) * stabPrice / 1e18;

        return (valueA + valueB) * 1e18 / supply;
    }

    // ─── Pause ──────────────────────────────────────────────────

    function pause() external {
        if (msg.sender != config.treasury() && !config.keeper(msg.sender)) revert NotAdmin();
        _pause();
    }

    function unpause() external {
        if (msg.sender != config.treasury()) revert NotAdmin();
        _unpause();
    }
}
