// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../../interfaces/IAzothCDP.sol";
import { IAzothVault } from "../../../interfaces/IAzothVault.sol";
import { PriceFetcher } from "../../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../../libraries/TokenMath.sol";
import { LendingAccounting } from "../../lending/libs/LendingAccounting.sol";
import { AzothALMLib } from "../../engine/libs/AzothALMLib.sol";

interface ISwapRouter {
    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    /// @notice Swaps tokens to receive an exact output amount
    function exactOutputSingle(ExactOutputSingleParams calldata params) external payable returns (uint256 amountIn);
}

library AzothVaultLib {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error ZeroAmount();
    error InsufficientShares();
    error SlippageShares();
    error SlippageVolatile();
    error NoSwapRouter();
    error TwapDeviation();

    // ─── State Struct ───────────────────────────────────────────
    struct VaultState {
        IAzothConfig config;
        bytes32 poolId;
        IAzothALM engine;
        IAzothCDP cdp;
        IERC20 volatile;
        IERC20 stable;
        uint8 decimalsVolatile;
        uint8 decimalsStable;
        uint256 totalCollateralALM;
        uint256 totalDebtStable;
        uint256 totalDepositedVolatile;
        uint256 seedLock;
        address swapRouter;
    }

    // ─── Constants ──────────────────────────────────────────────
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint32 private constant TWAP_WINDOW = 60;

    // ─── TWAP Guard ─────────────────────────────────────────────

    /// @notice Reverts if the spot tick deviates too far from the TWAP tick (manipulation guard)
    function checkTwapGuard(VaultState storage s) external view {
        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        IUniswapV3Pool pool = IUniswapV3Pool(p.uniPool);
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

            int24 maxDeviation = s.config.maxTwapDeviationTicks();
            if (maxDeviation == 0) maxDeviation = 100;
            if (deviation > maxDeviation) revert TwapDeviation();
        } catch { }
    }

    // ─── Pool Price Helpers ─────────────────────────────────────

    /// @notice Calculates how much stable to borrow for a given volatile amount using current pool price
    function borrowFromPoolPrice(VaultState storage s, uint256 volatileAmount) external view returns (uint256 borrowStable) {
        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        return _borrowFromPoolPrice(p, volatileAmount);
    }

    /// @notice Internal helper to compute stable borrow from pool spot price and range geometry
    function _borrowFromPoolPrice(IAzothConfig.PoolEntry memory p, uint256 volatileAmount) private view returns (uint256 borrowStable) {
        (uint160 sqrtPriceX96, int24 tick,,,,,) = IUniswapV3Pool(p.uniPool).slot0();
        int24 center = _alignNearest(tick, p.tickSpacing);
        borrowStable = AzothALMLib.stableForVolatile(volatileAmount, sqrtPriceX96, center, p.baseRangeTicks, p.wideRangeTicks, p.wideWeightBps);
    }

    /// @notice Rounds a tick to the nearest tick-spacing boundary
    function _alignNearest(int24 tick, int24 spacing) private pure returns (int24) {
        int24 floor;
        if (tick >= 0) {
            floor = (tick / spacing) * spacing;
        } else {
            floor = ((tick - spacing + 1) / spacing) * spacing;
        }
        int24 ceil = floor + spacing;
        return (tick - floor <= ceil - tick) ? floor : ceil;
    }

    // ─── Deposit ────────────────────────────────────────────────

    /// @notice Executes a deposit — borrows stable, adds LP to the ALM, locks collateral, returns shares
    function deposit(VaultState storage s, address user, uint256 volatileAmount, uint256 totalSupply, uint256 totalAssetsBefore)
        external
        returns (uint256 almMinted, uint256 borrowStable, uint256 sharesMinted)
    {
        if (volatileAmount == 0) revert ZeroAmount();

        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);

        // Compute borrow using pool price for exact LP ratio
        borrowStable = _borrowFromPoolPrice(p, volatileAmount);

        // Borrow stable from CDP
        s.cdp.openDebt(address(this), borrowStable);

        // Add liquidity to ALM
        s.volatile.forceApprove(address(s.engine), volatileAmount);
        s.stable.forceApprove(address(s.engine), borrowStable);
        (almMinted,,) = s.engine.addLiquidity(volatileAmount, borrowStable, 0, 0, address(this));

        // Lock ALM as collateral in CDP
        IERC20(address(s.engine)).forceApprove(address(s.cdp), almMinted);
        s.cdp.lockCollateral(address(this), almMinted);

        // Update state
        s.totalCollateralALM += almMinted;
        s.totalDebtStable += borrowStable;
        s.totalDepositedVolatile += volatileAmount;

        // Compute shares
        if (totalSupply == 0) {
            sharesMinted = volatileAmount - s.seedLock;
        } else {
            sharesMinted = totalAssetsBefore > 0 ? volatileAmount * totalSupply / totalAssetsBefore : volatileAmount;
        }
    }

    // ─── Withdraw ───────────────────────────────────────────────

    struct WithdrawResult {
        uint256 volatileOut;
        uint256 stableForDebt;
        uint256 almUnlocked;
        uint256 remainingStable;
    }

    /// @notice Executes a proportional withdrawal — unlocks ALM, removes LP, repays debt, returns tokens
    function withdraw(VaultState storage s, uint256 shares, uint256 totalSupply) external returns (WithdrawResult memory r) {
        // Proportional amounts
        r.almUnlocked = s.totalCollateralALM * shares / totalSupply;
        uint256 debtToRepay = s.totalDebtStable * shares / totalSupply;
        uint256 volDeduction = s.totalDepositedVolatile * shares / totalSupply;

        // Unlock ALM from CDP
        s.cdp.unlockCollateral(address(this), r.almUnlocked);

        // Remove liquidity from ALM
        IERC20(address(s.engine)).forceApprove(address(s.engine), r.almUnlocked);
        (uint256 gotA, uint256 gotB) = s.engine.removeLiquidity(r.almUnlocked, 0, 0, address(this));

        // Swap volatile for stable if pool didn't return enough
        if (gotB < debtToRepay && gotA > 0) {
            (gotA, gotB) = _swapVolatileForDebt(s, gotA, gotB, debtToRepay);
        }

        // Repay debt
        r.stableForDebt = gotB < debtToRepay ? gotB : debtToRepay;
        if (r.stableForDebt > 0) {
            s.stable.forceApprove(address(s.cdp), r.stableForDebt);
            s.cdp.settleDebt(address(this), r.stableForDebt);
        }

        // Update state
        s.totalCollateralALM -= r.almUnlocked;
        s.totalDebtStable -= r.stableForDebt;
        s.totalDepositedVolatile -= volDeduction;

        r.volatileOut = gotA;
        r.remainingStable = gotB > r.stableForDebt ? gotB - r.stableForDebt : 0;
    }

    // ─── TopUp ──────────────────────────────────────────────────

    struct TopUpResult {
        uint256 almMinted;
        uint256 excessA;
        uint256 excessB;
    }

    /// @notice Adds extra collateral by minting ALM from volatile and/or stable tokens
    function topUp(VaultState storage s, uint256 volatileAmount, uint256 stableAmount) external returns (TopUpResult memory r) {
        if (volatileAmount == 0 && stableAmount == 0) revert ZeroAmount();

        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);

        // Compute the correct ratio based on pool price and range geometry
        uint256 useA = volatileAmount;
        uint256 useB = stableAmount;

        if (useA > 0) {
            uint256 requiredB = _borrowFromPoolPrice(p, useA);
            if (requiredB <= useB) {
                useB = requiredB;
            } else {
                useA = useA * useB / requiredB;
                useB = _borrowFromPoolPrice(p, useA);
                if (useB > stableAmount) useB = stableAmount;
            }
        }

        s.volatile.forceApprove(address(s.engine), useA);
        s.stable.forceApprove(address(s.engine), useB);
        (r.almMinted,,) = s.engine.addLiquidity(useA, useB, 0, 0, address(this));

        IERC20(address(s.engine)).forceApprove(address(s.cdp), r.almMinted);
        s.cdp.lockCollateral(address(this), r.almMinted);

        s.totalCollateralALM += r.almMinted;

        r.excessA = volatileAmount - useA;
        r.excessB = stableAmount - useB;
    }

    // ─── PayDown ────────────────────────────────────────────────

    /// @notice Repays stable debt in the CDP to improve the vault's health factor
    function payDown(VaultState storage s, uint256 stableAmount) external {
        if (stableAmount == 0) revert ZeroAmount();

        s.stable.forceApprove(address(s.cdp), stableAmount);
        s.cdp.settleDebt(address(this), stableAmount);

        s.totalDebtStable -= stableAmount > s.totalDebtStable ? s.totalDebtStable : stableAmount;
    }

    // ─── Liquidate ──────────────────────────────────────────────

    /// @notice Liquidates the vault position by repaying debt and seizing ALM collateral via the CDP
    function liquidate(VaultState storage s, uint256 repayAmount) external returns (uint256 almSeized, uint256 actualRepaid) {
        s.stable.forceApprove(address(s.cdp), repayAmount);
        uint256 stableBefore = s.stable.balanceOf(address(this));
        almSeized = s.cdp.seize(address(this), repayAmount);
        actualRepaid = stableBefore - s.stable.balanceOf(address(this));

        s.totalCollateralALM -= almSeized > s.totalCollateralALM ? s.totalCollateralALM : almSeized;
        s.totalDebtStable -= actualRepaid > s.totalDebtStable ? s.totalDebtStable : actualRepaid;
    }

    // ─── View Helpers ───────────────────────────────────────────

    /// @notice Computes net vault equity in volatile-token terms (collateral USD minus debt USD)
    function computeTotalAssets(VaultState storage s, uint256 totalSupply) external view returns (uint256) {
        if (totalSupply == 0) return 0;

        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 almPrice = _almPriceUSD(s, p);
        uint256 collateralUSD = s.totalCollateralALM * almPrice / 1e18;
        uint256 debtUSD = TokenMath.toUSD(s.totalDebtStable, stabPrice, s.decimalsStable);

        if (collateralUSD <= debtUSD) return 0;
        return TokenMath.fromUSD(collateralUSD - debtUSD, volPrice, s.decimalsVolatile);
    }

    /// @notice Computes the vault's health factor using oracle prices and the liquidation threshold
    function computeHealthFactor(VaultState storage s) external view returns (uint256) {
        if (s.totalDebtStable == 0) return type(uint256).max;

        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        uint256 almPrice = _almPriceUSD(s, p);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint24 liqThreshold = s.config.liquidationThresholdBps();

        return LendingAccounting.computeHealthFactor(s.totalCollateralALM, almPrice, s.totalDebtStable, stabPrice, s.decimalsStable, liqThreshold);
    }

    /// @notice Computes the USD price of one ALM token from its underlying holdings
    function _almPriceUSD(VaultState storage s, IAzothConfig.PoolEntry memory p) private view returns (uint256) {
        uint256 supply = IERC20(address(s.engine)).totalSupply();
        if (supply == 0) return PriceFetcher.readUSD(p.feedVolatile);

        (uint256 holdA, uint256 holdB) = s.engine.totalHoldingsWithFees();
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 valueA = TokenMath.normalize(holdA, p.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdB, p.decimalsStable) * stabPrice / 1e18;

        return (valueA + valueB) * 1e18 / supply;
    }

    // ─── Internal ───────────────────────────────────────────────

    /// @notice Swaps volatile tokens for stable via the swap router to cover a debt shortfall
    function _swapVolatileForDebt(VaultState storage s, uint256 gotA, uint256 gotB, uint256 debtToRepay)
        private
        returns (uint256 remainingA, uint256 totalStable)
    {
        uint256 shortfall = debtToRepay - gotB;

        address router = s.swapRouter;
        if (router == address(0)) revert NoSwapRouter();

        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        uint24 fee = uint24(IUniswapV3Pool(p.uniPool).fee());

        s.volatile.forceApprove(router, gotA);
        try ISwapRouter(router).exactOutputSingle(
            ISwapRouter.ExactOutputSingleParams({
                tokenIn: address(s.volatile),
                tokenOut: address(s.stable),
                fee: fee,
                recipient: address(this),
                deadline: block.timestamp,
                amountOut: shortfall,
                amountInMaximum: gotA,
                sqrtPriceLimitX96: 0
            })
        ) returns (uint256 amountIn) {
            s.volatile.forceApprove(router, 0);
            remainingA = gotA - amountIn;
            totalStable = gotB + shortfall;
        } catch {
            s.volatile.forceApprove(router, 0);
            remainingA = gotA;
            totalStable = gotB;
        }
    }
}
