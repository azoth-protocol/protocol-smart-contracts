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
        uint256 almHeld;
        uint256 stableDebt;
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

    function allStakes(address user) external view returns (StakeView[] memory);
    function stakeDetails(address user, bytes32 poolId) external view returns (StakeView memory);
    function hasPosition(address user, bytes32 poolId) external view returns (bool);
    function previewOpen(bytes32 poolId, uint256 volatileAmount) external view returns (OpenPreview memory);
    function previewClose(address user, bytes32 poolId) external view returns (ClosePreview memory);
    function poolVolatileDeposited(bytes32 poolId) external view returns (uint256);
    function poolActiveUsers(bytes32 poolId) external view returns (uint256);
}
