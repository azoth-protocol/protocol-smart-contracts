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

    /// @notice Deploy the viewer with references to the CDP, config, and pool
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

    /// @notice Return the price of one vault share in stable token units
    function sharePrice() external view override returns (uint256) {
        uint256 supply = IERC20(address(lending)).totalSupply();
        uint8 dec = _stableDecimals();
        uint256 unit = 10 ** dec;
        if (supply == 0) return unit;
        return lending.totalAssets() * unit / supply;
    }

    /// @notice Return total assets backing the lending vault
    function poolTotalAssets() external view override returns (uint256) {
        return lending.totalAssets();
    }

    // ── Pool state ─────────────────────────────────────────

    /// @notice Return stablecoins available for new borrows
    function availableToBorrow() external view override returns (uint256) {
        return lending.poolAvailable();
    }

    /// @notice Return current pool utilization in basis points
    function utilizationBps() external view override returns (uint256) {
        uint256 deposits = lending.poolDeposits();
        if (deposits == 0) return 0;
        return lending.poolBorrowed() * 10000 / deposits;
    }

    /// @notice Return total stablecoins deposited by liquidity providers
    function totalSupplied() external view override returns (uint256) {
        return lending.poolDeposits();
    }

    /// @notice Return total stablecoins currently lent out
    function totalBorrowed() external view override returns (uint256) {
        return lending.poolBorrowed();
    }

    /// @notice Return total ALM tokens locked as collateral
    function totalCollateral() external view override returns (uint256) {
        return lending.totalCollateralALM();
    }

    /// @notice Return USD value of all locked collateral (WAD)
    function totalCollateralValueUSD() external view override returns (uint256) {
        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 almPrice = _almPriceWAD(pool);
        uint256 collateral = lending.totalCollateralALM();
        // ALM is 18 dec, so normalize is identity
        return collateral * almPrice / 1e18;
    }

    /// @notice Return cumulative stable fees earned from CDP operations
    function cumulativeFeesEarned() external view override returns (uint256) {
        return lending.earnedFeesStable();
    }

    /// @notice Return pending unharvested fees from the ALM (stub, returns zeros)
    function unharvestableFees() external pure override returns (uint256 valueA, uint256 valueB, uint256 valueUSD) {
        // Not implemented — would require reading pending ALM fees
        return (0, 0, 0);
    }

    /// @notice Return active debt count (stub, returns zero without enumeration)
    function activeDebtCount() external pure override returns (uint256) {
        // Not trackable from viewer without enumeration support in CDP
        return 0;
    }

    // ── Per-user (supplier) ────────────────────────────────

    /// @notice Preview how many stablecoins a share amount would redeem for
    function previewRedeem(uint256 shares) external view override returns (uint256 usdc) {
        uint256 supply = IERC20(address(lending)).totalSupply();
        if (supply == 0) return 0;
        return shares * lending.totalAssets() / supply;
    }

    /// @notice Preview how many shares a stable deposit would mint
    function previewSupply(uint256 usdc) external view override returns (uint256 shares) {
        uint256 assets = lending.totalAssets();
        if (assets == 0) return usdc; // 1:1 when empty
        uint256 supply = IERC20(address(lending)).totalSupply();
        return usdc * supply / assets;
    }

    // ── Per-user (borrower) ────────────────────────────────

    /// @notice Return full debt position details including health factor and liquidation status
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

    /// @notice Return the volatile token price at which the user becomes liquidatable
    function liquidationTriggerPrice(address user) external view override returns (uint256 priceUSD) {
        (uint256 collateralALM, uint256 owedStable) = _readDebt(user);
        if (collateralALM == 0) return type(uint256).max;
        if (owedStable == 0) return 0;

        IAzothConfig.PoolEntry memory pool = config.getPool(poolId);
        uint256 stabPrice = PriceFetcher.readUSD(pool.feedStable);
        uint256 volPrice = PriceFetcher.readUSD(pool.feedVolatile);

        uint256 volValuePerALM;
        uint256 stabValuePerALM;
        {
            IAzothALM engine = IAzothALM(pool.engine);
            (uint256 holdA, uint256 holdB) = engine.totalHoldings();
            uint256 supply = IERC20(address(engine)).totalSupply();
            if (supply == 0) return type(uint256).max;

            volValuePerALM = TokenMath.normalize(holdA, pool.decimalsVolatile) * volPrice / (1e18 * supply / 1e18);
            stabValuePerALM = TokenMath.normalize(holdB, pool.decimalsStable) * stabPrice / (1e18 * supply / 1e18);
        }

        uint256 requiredCollateralUSD;
        {
            uint256 owedValueUSD = TokenMath.normalize(owedStable, _stableDecimals()) * stabPrice / 1e18;
            requiredCollateralUSD = owedValueUSD * 10000 / uint256(config.liquidationThresholdBps());
        }

        uint256 stablePortion = collateralALM * stabValuePerALM / 1e18;
        if (requiredCollateralUSD <= stablePortion) return 0;

        uint256 neededFromVolatile = requiredCollateralUSD - stablePortion;
        uint256 volPortion = collateralALM * volValuePerALM / 1e18;
        if (volPortion == 0) return type(uint256).max;

        priceUSD = neededFromVolatile * volPrice / volPortion;
    }

    /// @notice Return the max stable amount a liquidator can repay for this user
    function maxRepayableForLiquidation(address user) external view override returns (uint256) {
        (, uint256 owedStable) = _readDebt(user);
        if (owedStable == 0) return 0;

        // Check if position is liquidatable
        (,,,,, uint256 hf,) = this.debtPosition(user);
        if (hf >= 1e18) return 0;

        uint16 maxCloseBps = config.maxLiquidationCloseBps();
        return owedStable * uint256(maxCloseBps) / 10000;
    }

    /// @notice Return a borrower's net equity in USD (WAD)
    function borrowerEquityUSD(address user) external view override returns (uint256) {
        (, uint256 collateralValueUSD,, uint256 owedValueUSD,,,) = this.debtPosition(user);
        if (collateralValueUSD <= owedValueUSD) return 0;
        return collateralValueUSD - owedValueUSD;
    }

    /// @notice Return a borrower's net equity denominated in volatile token units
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
