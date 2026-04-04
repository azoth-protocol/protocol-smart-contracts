// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IHubViewer {
    struct StakeView {
        bytes32 poolId;
        address volatile;
        address stable;
        string volatileSymbol;
        string stableSymbol;
        uint256 depositedVolatile;
        uint256 vaultShares;
        uint48 openedAt;
        uint256 almValueUSD;
        uint256 debtValueUSD;
        uint256 equityUSD;
        uint256 equityInVolatile;
        uint256 collateralRatioBps;
        uint256 healthFactor;
        bool liquidatable;
        uint256 liquidationPrice;
        int256 pnlUSD;
        uint256 currentVolatilePrice;
    }

    struct OpenPreview {
        uint256 willBorrowStable;
        uint256 estimatedALM;
        uint256 initialCollateralRatioBps;
        uint256 liquidationPriceUSD;
    }

    struct ClosePreview {
        uint256 almToBurn;
        uint256 estimatedVolatileBack;
        uint256 estimatedStableBack;
        uint256 debtToRepay;
        uint256 netVolatileAfterDebt;
        int256 pnlVsHolding;
    }

    /// @notice Returns enriched stake views for all pools where the user has a position
    function allStakes(address user) external view returns (StakeView[] memory);
    /// @notice Returns a detailed stake view for a specific user and pool
    function stakeDetails(address user, bytes32 poolId) external view returns (StakeView memory);
    /// @notice Checks whether a user has an active position in a given pool
    function hasPosition(address user, bytes32 poolId) external view returns (bool);
    /// @notice Simulates opening a position and returns estimated borrow, shares, CR, and liquidation price
    function previewOpen(bytes32 poolId, uint256 volatileAmount) external view returns (OpenPreview memory);
    /// @notice Simulates closing a position and returns estimated volatile back, debt, and PnL
    function previewClose(address user, bytes32 poolId) external view returns (ClosePreview memory);
    /// @notice Returns total volatile deposited across all users in a pool
    function poolVolatileDeposited(bytes32 poolId) external view returns (uint256);
    /// @notice Returns the number of active users in a pool
    function poolActiveUsers(bytes32 poolId) external view returns (uint256);
}
