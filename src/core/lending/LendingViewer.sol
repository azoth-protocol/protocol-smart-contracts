// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothCDP } from "../../interfaces/IAzothCDP.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { ILendingViewer } from "../../interfaces/ILendingViewer.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { LendingAccounting } from "./libs/LendingAccounting.sol";

/// @title LendingViewer — All CDP read functions (not proxied)
contract LendingViewer is ILendingViewer {
    error DebtsCallFailed();
    error StableDecimalsCallFailed();

    IAzothCDP public immutable lending;
    IAzothConfig public immutable config;
    bytes32 public immutable poolId;

    constructor(address _lending, address _config, bytes32 _poolId) {
        lending = IAzothCDP(_lending);
        config = IAzothConfig(_config);
        poolId = _poolId;
    }

    // ── Internal helpers ─────────────────────────────────────

    /// @dev Read a user's debt entry from the CDP contract.
    ///      The public mapping getter returns (uint256, uint256).
    function _readDebt(address user) internal view returns (uint256 collateralALM, uint256 owedStable) {
        // debts is a public mapping on AzothCDP but not on IAzothCDP,
        // so we call via low-level staticcall.
        (bool ok, bytes memory data) = address(lending).staticcall(abi.encodeWithSignature("debts(address)", user));
        if (!ok) revert DebtsCallFailed();
        (collateralALM, owedStable) = abi.decode(data, (uint256, uint256));
    }

    /// @dev Read stableDecimals from the CDP contract.
    function _stableDecimals() internal view returns (uint8) {
        (bool ok, bytes memory data) = address(lending).staticcall(abi.encodeWithSignature("stableDecimals()"));
        if (!ok) revert StableDecimalsCallFailed();
        return abi.decode(data, (uint8));
    }

    /// @dev Compute ALM token price in WAD (18 decimals) using pool holdings and feeds.
    function _almPriceWAD(IAzothConfig.PoolEntry memory pool) internal view returns (uint256) {
        IAzothALM engine = IAzothALM(pool.engine);
        (uint256 holdA, uint256 holdB) = engine.totalHoldings();
        uint256 supply = IERC20(address(engine)).totalSupply();
        if (supply == 0) return 0;

        uint256 volPrice = PriceFetcher.readUSD(pool.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(pool.feedStable);

        uint256 valueA = TokenMath.normalize(holdA, pool.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdB, pool.decimalsStable) * stabPrice / 1e18;

        return (valueA + valueB) * 1e18 / supply;
    }

    // ── Share pricing ──────────────────────────────────────

    function sharePrice() external view override returns (uint256) {
        // Total supply of the ERC4626 vault shares
        uint256 supply = IERC20(address(lending)).totalSupply();
        if (supply == 0) return 1e6;
        return lending.totalAssets() * 1e6 / supply;
    }

    function poolTotalAssets() external view override returns (uint256) {
        return lending.totalAssets();
    }

    // ── Pool state ─────────────────────────────────────────

    function availableToBorrow() external view override returns (uint256) {
        return lending.poolAvailable();
    }

    function utilizationBps() external view override returns (uint256) {
        uint256 deposits = lending.poolDeposits();
        if (deposits == 0) return 0;
        return lending.poolBorrowed() * 10000 / deposits;
    }

    function totalSupplied() external view override returns (uint256) {
        return lending.poolDeposits();
    }

    function totalBorrowed() external view override returns (uint256) {
        return lending.poolBorrowed();
    }

    function totalCollateral() external view override returns (uint256) {
        return lending.totalCollateralALM();
    }

    function totalCollateralValueUSD() external view override returns (uint256) {
        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 almPrice = _almPriceWAD(pool);
        uint256 collateral = lending.totalCollateralALM();
        // ALM is 18 dec, so normalize is identity
        return collateral * almPrice / 1e18;
    }

    function cumulativeFeesEarned() external view override returns (uint256) {
        return lending.earnedFeesStable();
    }

    function unharvestableFees() external view override returns (uint256 valueA, uint256 valueB, uint256 valueUSD) {
        // Not implemented — would require reading pending ALM fees
        return (0, 0, 0);
    }

    function activeDebtCount() external view override returns (uint256) {
        // Not trackable from viewer without enumeration support in CDP
        return 0;
    }

    // ── Per-user (supplier) ────────────────────────────────

    function previewRedeem(uint256 shares) external view override returns (uint256 usdc) {
        uint256 supply = IERC20(address(lending)).totalSupply();
        if (supply == 0) return 0;
        return shares * lending.totalAssets() / supply;
    }

    function previewSupply(uint256 usdc) external view override returns (uint256 shares) {
        uint256 assets = lending.totalAssets();
        if (assets == 0) return usdc; // 1:1 when empty
        uint256 supply = IERC20(address(lending)).totalSupply();
        return usdc * supply / assets;
    }

    // ── Per-user (borrower) ────────────────────────────────

    function debtPosition(address user)
        external
        view
        override
        returns (
            uint256 collateralALM,
            uint256 collateralValueUSD,
            uint256 owedStable,
            uint256 owedValueUSD,
            uint256 collateralRatioBps,
            uint256 healthFactor,
            bool liquidatable
        )
    {
        (collateralALM, owedStable) = _readDebt(user);

        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 almPrice = _almPriceWAD(pool);
        uint256 stabPrice = PriceFetcher.readUSD(pool.feedStable);
        uint8 stableDec = _stableDecimals();
        uint24 liqThresholdBps = config.liquidationThresholdBps();

        // ALM is 18 dec ERC20, normalize is identity
        collateralValueUSD = collateralALM * almPrice / 1e18;

        // Stable debt to USD (WAD)
        owedValueUSD = TokenMath.normalize(owedStable, stableDec) * stabPrice / 1e18;

        if (owedValueUSD == 0) {
            collateralRatioBps = type(uint256).max;
            healthFactor = type(uint256).max;
            liquidatable = false;
        } else {
            collateralRatioBps = collateralValueUSD * 10000 / owedValueUSD;
            healthFactor = collateralValueUSD * 1e18 * 10000 / (owedValueUSD * uint256(liqThresholdBps));
            liquidatable = healthFactor < 1e18;
        }
    }

    function liquidationTriggerPrice(address user) external view override returns (uint256 priceUSD) {
        (uint256 collateralALM, uint256 owedStable) = _readDebt(user);
        if (collateralALM == 0) return type(uint256).max;
        if (owedStable == 0) return 0;

        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 stabPrice = PriceFetcher.readUSD(pool.feedStable);
        uint8 stableDec = _stableDecimals();
        uint24 liqThresholdBps = config.liquidationThresholdBps();

        // Compute current ALM price and its volatile component
        IAzothALM engine = IAzothALM(pool.engine);
        (uint256 holdA, uint256 holdB) = engine.totalHoldings();
        uint256 supply = IERC20(address(engine)).totalSupply();
        if (supply == 0) return type(uint256).max;

        uint256 volPrice = PriceFetcher.readUSD(pool.feedVolatile);

        // Value of volatile holdings per ALM token (WAD-scaled)
        uint256 volValuePerALM = TokenMath.normalize(holdA, pool.decimalsVolatile) * volPrice / (1e18 * supply / 1e18);
        // Simplification: stable part of ALM doesn't depend on volatile price
        uint256 stabValuePerALM = TokenMath.normalize(holdB, pool.decimalsStable) * stabPrice / (1e18 * supply / 1e18);

        // At liquidation threshold:
        // collateralALM * almPrice_at_liq * liqThresholdBps / 10000 = owedValueUSD
        // almPrice_at_liq = stabValuePerALM + volValuePerALM * (triggerVolPrice / currentVolPrice)
        // Solving for triggerVolPrice:
        uint256 owedValueUSD = TokenMath.normalize(owedStable, stableDec) * stabPrice / 1e18;
        uint256 requiredCollateralUSD = owedValueUSD * 10000 / uint256(liqThresholdBps);

        // requiredCollateralUSD = collateralALM * (stabValuePerALM + volValuePerALM * triggerPrice / volPrice) / 1e18
        // collateralALM * stabValuePerALM / 1e18 is the stable portion of collateral
        uint256 stablePortion = collateralALM * stabValuePerALM / 1e18;

        if (requiredCollateralUSD <= stablePortion) {
            // Stable portion alone covers the debt — no volatile price can trigger liquidation
            return 0;
        }

        uint256 neededFromVolatile = requiredCollateralUSD - stablePortion;
        // neededFromVolatile = collateralALM * volValuePerALM * triggerPrice / (volPrice * 1e18)
        // triggerPrice = neededFromVolatile * volPrice * 1e18 / (collateralALM * volValuePerALM)
        uint256 volPortion = collateralALM * volValuePerALM / 1e18;
        if (volPortion == 0) return type(uint256).max;

        priceUSD = neededFromVolatile * volPrice / volPortion;
    }

    function maxRepayableForLiquidation(address user) external view override returns (uint256) {
        (, uint256 owedStable) = _readDebt(user);
        if (owedStable == 0) return 0;

        // Check if position is liquidatable
        (,,,,, uint256 hf,) = this.debtPosition(user);
        if (hf >= 1e18) return 0;

        uint16 maxCloseBps = config.maxLiquidationCloseBps();
        return owedStable * uint256(maxCloseBps) / 10000;
    }

    function borrowerEquityUSD(address user) external view override returns (uint256) {
        (, uint256 collateralValueUSD,, uint256 owedValueUSD,,,) = this.debtPosition(user);
        if (collateralValueUSD <= owedValueUSD) return 0;
        return collateralValueUSD - owedValueUSD;
    }

    function borrowerEquityInVolatile(address user) external view override returns (uint256) {
        (, uint256 collateralValueUSD,, uint256 owedValueUSD,,,) = this.debtPosition(user);
        if (collateralValueUSD <= owedValueUSD) return 0;
        uint256 equityUSD = collateralValueUSD - owedValueUSD;

        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 volPrice = PriceFetcher.readUSD(pool.feedVolatile);
        if (volPrice == 0) return 0;

        // equityUSD is WAD, volPrice is WAD → result is WAD (18 dec)
        uint256 equityInVolWAD = equityUSD * 1e18 / volPrice;
        return TokenMath.denormalize(equityInVolWAD, pool.decimalsVolatile);
    }
}
