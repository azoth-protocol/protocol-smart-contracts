// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAzothLens {
    struct ProtocolSnapshot {
        uint256 totalValueLockedUSD;
        uint256 totalStableSupplied;
        uint256 totalStableBorrowed;
        uint256 totalStableAvailable;
        uint256 totalFeesEarnedUSD;
        uint256 activePools;
        uint256 activePositions;
    }

    struct PoolCard {
        bytes32 poolId;
        address volatile;
        address stable;
        string volatileSymbol;
        string stableSymbol;
        uint8 decimalsVolatile;
        uint8 decimalsStable;
        uint24 feeTier;
        uint256 engineTVL_USD;
        uint256 almSupply;
        uint256 almPriceUSD;
        int24 currentTick;
        int24[2] wideRange;
        int24[2] baseRange;
        int24[2] limitRange;
        uint128 wideLiquidity;
        uint128 baseLiquidity;
        uint128 limitLiquidity;
        uint256 cdpTotalSupplied;
        uint256 cdpAvailable;
        uint256 cdpUtilBps;
        uint256 cdpSharePrice;
        uint256 cdpFeesEarned;
        uint256 totalDepositsVolatile;
        uint256 activeUsers;
        uint256 vaultSharePrice;
        uint256 vaultTotalShares;
        uint256 vaultTotalCollateralALM;
        uint256 vaultTotalDebtStable;
        uint256 vaultHealthFactor;
        uint256 estimatedLpApyBps;
        uint256 estimatedSupplyApyBps;
        bool live;
    }

    struct PortfolioEntry {
        bytes32 poolId;
        string pairLabel;
        uint256 depositedVolatile;
        uint256 currentEquityUSD;
        uint256 currentEquityVolatile;
        int256 pnlUSD;
        int256 pnlPercent;
        uint256 collateralRatioBps;
        uint256 healthFactor;
        bool liquidatable;
        uint256 liquidationPriceUSD;
        uint256 vaultShares;
        uint256 almValueUSD;
        uint256 debtValueUSD;
    }

    struct SupplierView {
        bytes32 poolId;
        string pairLabel;
        uint256 sharesHeld;
        uint256 shareValueUSD;
        uint256 redeemableUSDC;
        uint256 apyBps;
    }

    struct LiquidatablePosition {
        address user;
        bytes32 poolId;
        uint256 debt;
        uint256 collateralValueUSD;
        uint256 healthFactor;
        uint256 maxRepay;
        uint256 estimatedBonus;
    }

    function protocolSnapshot() external view returns (ProtocolSnapshot memory);
    function poolCard(bytes32 poolId) external view returns (PoolCard memory);
    function allPoolCards() external view returns (PoolCard[] memory);
    function userPortfolio(address user) external view returns (PortfolioEntry[] memory);
    function userPortfolioEntry(address user, bytes32 poolId) external view returns (PortfolioEntry memory);
    function supplierPositions(address user) external view returns (SupplierView[] memory);
    function estimateOpen(bytes32 poolId, uint256 volatileAmount) external view returns (uint256 borrow, uint256 estALM, uint256 crBps, uint256 liqPrice);
    function estimateClose(address user, bytes32 poolId) external view returns (uint256 estVolatile, uint256 debtRepay, int256 estPnl);
    function estimateTopUp(address user, bytes32 poolId, uint256 amtA, uint256 amtB)
        external
        view
        returns (uint256 estALM, uint256 newCR, uint256 newLiqPrice);
    function estimatePayDown(address user, bytes32 poolId, uint256 stable) external view returns (uint256 newDebt, uint256 newCR, uint256 newLiqPrice);
    function volatilePrice(bytes32 poolId) external view returns (uint256);
    function stablePrice(bytes32 poolId) external view returns (uint256);
    function spotTick(bytes32 poolId) external view returns (int24);
    function twapTick(bytes32 poolId) external view returns (int24);
    function scanLiquidatable(address[] calldata users) external view returns (LiquidatablePosition[] memory);
}
