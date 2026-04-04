// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../interfaces/IAzothCDP.sol";
import { IAzothVault } from "../../interfaces/IAzothVault.sol";
import { IAzothHub } from "../../interfaces/IAzothHub.sol";
import { IEngineViewer } from "../../interfaces/IEngineViewer.sol";
import { ILendingViewer } from "../../interfaces/ILendingViewer.sol";
import { IHubViewer } from "../../interfaces/IHubViewer.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";

/// @title AzothLensLib — Pure computation helpers for the Lens
library AzothLensLib {
    // ─── ALM Reads ──────────────────────────────────────────────

    struct ALMSnapshot {
        uint256 totalSupply;
        uint256 totalA;
        uint256 totalB;
        uint256 totalAWithFees;
        uint256 totalBWithFees;
        uint256 priceUSD;
        uint256 priceInA;
        uint256 priceInB;
        uint256 tvlUSD;
        int24 currentTick;
        uint160 currentSqrtPrice;
        int24 wLower;
        int24 wUpper;
        int24 bLower;
        int24 bUpper;
        int24 lLower;
        int24 lUpper;
        uint128 wideLiquidity;
        uint128 baseLiquidity;
        uint128 limitLiquidity;
        int24 anchor;
        uint48 lastRebalance;
        uint128 treasuryOwedA;
        uint128 treasuryOwedB;
        uint128 cdpOwedA;
        uint128 cdpOwedB;
        uint128 grossFeeA;
        uint128 grossFeeB;
        uint128 cdpFeeA;
        uint128 cdpFeeB;
        uint128 treasuryFeeA;
        uint128 treasuryFeeB;
        uint128 vaultFeeA;
        uint128 vaultFeeB;
        uint256 cooldownRemaining;
        bool rebalanceReady;
        int24 twapTick;
        uint256 depositRatio;
    }

    /// @notice Reads all ALM engine data into a single snapshot struct
    function almSnapshot(IEngineViewer ev, IAzothALM alm) external view returns (ALMSnapshot memory s) {
        s.totalSupply = IERC20(address(alm)).totalSupply();
        (s.totalA, s.totalB) = alm.totalHoldings();
        (s.totalAWithFees, s.totalBWithFees) = alm.totalHoldingsWithFees();
        s.priceUSD = ev.totalMinted() > 0 ? ev.tokenPriceUSD() : 0;
        s.priceInA = ev.totalMinted() > 0 ? ev.tokenPriceInA() : 0;
        s.priceInB = ev.totalMinted() > 0 ? ev.tokenPriceInB() : 0;
        s.tvlUSD = ev.totalValueUSD();
        s.currentTick = ev.currentTick();
        s.currentSqrtPrice = ev.currentSqrtPrice();
        (s.wLower, s.wUpper, s.bLower, s.bUpper, s.lLower, s.lUpper) = ev.activeRanges();
        (s.wideLiquidity, s.baseLiquidity, s.limitLiquidity) = ev.rangeLiquidities();
        s.anchor = ev.anchorTick();
        s.lastRebalance = ev.lastRebalanceTimestamp();
        s.treasuryOwedA = alm.treasuryOwedA();
        s.treasuryOwedB = alm.treasuryOwedB();
        s.cdpOwedA = alm.cdpOwedA();
        s.cdpOwedB = alm.cdpOwedB();
        (s.grossFeeA, s.grossFeeB) = ev.grossPendingFees();
        (s.cdpFeeA, s.cdpFeeB) = ev.cdpPendingFees();
        (s.treasuryFeeA, s.treasuryFeeB) = ev.treasuryPendingFees();
        (s.vaultFeeA, s.vaultFeeB) = ev.vaultPendingFees();
        s.cooldownRemaining = ev.cooldownRemaining();
        (s.rebalanceReady,) = ev.isRebalanceReady();
        s.twapTick = ev.twapTick();
        s.depositRatio = ev.depositRatio();
    }

    // ─── CDP Reads ──────────────────────────────────────────────

    struct CDPSnapshot {
        uint256 totalSupply;
        uint256 totalAssets;
        uint256 sharePrice;
        uint256 poolDeposits;
        uint256 poolBorrowed;
        uint256 poolAvailable;
        uint256 earnedFeesStable;
        uint256 totalCollateralALM;
        uint256 totalOwedStable;
        uint256 utilizationBps;
        uint256 availableToBorrow;
    }

    /// @notice Reads all CDP lending data into a single snapshot struct
    function cdpSnapshot(ILendingViewer lv, IAzothCDP cdp) external view returns (CDPSnapshot memory s) {
        s.totalSupply = IERC20(address(cdp)).totalSupply();
        s.totalAssets = cdp.totalAssets();
        s.sharePrice = lv.sharePrice();
        s.poolDeposits = cdp.poolDeposits();
        s.poolBorrowed = cdp.poolBorrowed();
        s.poolAvailable = cdp.poolAvailable();
        s.earnedFeesStable = cdp.earnedFeesStable();
        s.totalCollateralALM = cdp.totalCollateralALM();
        s.totalOwedStable = cdp.totalOwedStable();
        s.utilizationBps = lv.utilizationBps();
        s.availableToBorrow = lv.availableToBorrow();
    }

    // ─── Vault Reads ────────────────────────────────────────────

    struct VaultSnapshot {
        uint256 totalSupply;
        uint256 totalAssets;
        uint256 sharePrice;
        uint256 totalCollateralALM;
        uint256 totalDebtStable;
        uint256 healthFactor;
    }

    /// @notice Reads vault state into a single snapshot struct
    function vaultSnapshot(IAzothVault vault) external view returns (VaultSnapshot memory s) {
        s.totalSupply = IERC20(address(vault)).totalSupply();
        s.totalAssets = vault.totalAssets();
        s.sharePrice = vault.sharePrice();
        s.totalCollateralALM = vault.totalCollateralALM();
        s.totalDebtStable = vault.totalDebtStable();
        s.healthFactor = vault.healthFactor();
    }

    // ─── Config Reads ───────────────────────────────────────────

    struct ConfigSnapshot {
        address treasury;
        address hub;
        uint16 cdpFeeShareBps;
        uint16 protocolFeeShareBps;
        uint24 liquidationThresholdBps;
        uint16 liquidationBonusBps;
        uint16 maxLiquidationCloseBps;
        uint32 rebalanceCooldownSeconds;
        uint32 twapWindowSeconds;
        int24 maxTwapDeviationTicks;
        int24 minTickMovement;
        uint24 maxSwapSlippageBps;
        uint24 maxUtilizationBps;
        uint256 poolCount;
    }

    /// @notice Reads all global config parameters into a single snapshot struct
    function configSnapshot(IAzothConfig cfg) external view returns (ConfigSnapshot memory s) {
        s.treasury = cfg.treasury();
        s.hub = cfg.hub();
        s.cdpFeeShareBps = cfg.cdpFeeShareBps();
        s.protocolFeeShareBps = cfg.protocolFeeShareBps();
        s.liquidationThresholdBps = cfg.liquidationThresholdBps();
        s.liquidationBonusBps = cfg.liquidationBonusBps();
        s.maxLiquidationCloseBps = cfg.maxLiquidationCloseBps();
        s.rebalanceCooldownSeconds = cfg.rebalanceCooldownSeconds();
        s.twapWindowSeconds = cfg.twapWindowSeconds();
        s.maxTwapDeviationTicks = cfg.maxTwapDeviationTicks();
        s.minTickMovement = cfg.minTickMovement();
        s.maxSwapSlippageBps = cfg.maxSwapSlippageBps();
        s.maxUtilizationBps = cfg.maxUtilizationBps();
        s.poolCount = cfg.getPoolCount();
    }

    // ─── User Balance Reads ─────────────────────────────────────

    struct UserBalances {
        uint256 almShares;
        uint256 almValueUSD;
        uint256 cdpShares;
        uint256 cdpRedeemable;
        uint256 cdpValueUSD;
        uint256 vaultShares;
        uint256 vaultEquityVolatile;
        uint256 vaultEquityUSD;
    }

    /// @notice Reads a user's ALM, CDP, and vault balances with USD valuations in one call
    function userBalances(address user, IAzothALM alm, IAzothCDP cdp, IAzothVault vault, IEngineViewer ev, ILendingViewer lv, IAzothConfig.PoolEntry memory p)
        external
        view
        returns (UserBalances memory b)
    {
        // ALM
        b.almShares = IERC20(address(alm)).balanceOf(user);
        if (b.almShares > 0 && IERC20(address(alm)).totalSupply() > 0) {
            b.almValueUSD = b.almShares * ev.tokenPriceUSD() / 1e18;
        }

        // CDP
        b.cdpShares = IERC20(address(cdp)).balanceOf(user);
        if (b.cdpShares > 0) {
            uint256 cdpSupply = IERC20(address(cdp)).totalSupply();
            b.cdpRedeemable = cdpSupply > 0 ? b.cdpShares * cdp.totalAssets() / cdpSupply : 0;
            uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
            b.cdpValueUSD = TokenMath.toUSD(b.cdpRedeemable, stabPrice, p.decimalsStable);
        }

        // Vault
        b.vaultShares = IERC20(address(vault)).balanceOf(user);
        if (b.vaultShares > 0) {
            uint256 vaultSupply = IERC20(address(vault)).totalSupply();
            if (vaultSupply > 0) {
                b.vaultEquityVolatile = vault.totalAssets() * b.vaultShares / vaultSupply;
                uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
                b.vaultEquityUSD = TokenMath.toUSD(b.vaultEquityVolatile, volPrice, p.decimalsVolatile);
            }
        }
    }

    // ─── Debt Position Read ─────────────────────────────────────

    struct DebtView {
        uint256 collateralALM;
        uint256 collateralValueUSD;
        uint256 owedStable;
        uint256 owedValueUSD;
        uint256 collateralRatioBps;
        uint256 healthFactor;
        bool liquidatable;
        uint256 liquidationTriggerPrice;
        uint256 maxRepayable;
        uint256 equityUSD;
        uint256 equityInVolatile;
    }

    /// @notice Reads a borrower's full debt position including equity and liquidation trigger price
    function debtView(address user, ILendingViewer lv) external view returns (DebtView memory d) {
        (d.collateralALM, d.collateralValueUSD, d.owedStable, d.owedValueUSD, d.collateralRatioBps, d.healthFactor, d.liquidatable) = lv.debtPosition(user);
        d.liquidationTriggerPrice = lv.liquidationTriggerPrice(user);
        d.maxRepayable = lv.maxRepayableForLiquidation(user);
        d.equityUSD = lv.borrowerEquityUSD(user);
        d.equityInVolatile = lv.borrowerEquityInVolatile(user);
    }
}
