// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface ILendingViewer {
    function sharePrice() external view returns (uint256);
    function poolTotalAssets() external view returns (uint256);
    function availableToBorrow() external view returns (uint256);
    function utilizationBps() external view returns (uint256);
    function totalSupplied() external view returns (uint256);
    function totalBorrowed() external view returns (uint256);
    function totalCollateral() external view returns (uint256);
    function totalCollateralValueUSD() external view returns (uint256);
    function cumulativeFeesEarned() external view returns (uint256);
    function unharvestableFees() external view returns (uint256 valueA, uint256 valueB, uint256 valueUSD);
    function activeDebtCount() external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256 usdc);
    function previewSupply(uint256 usdc) external view returns (uint256 shares);
    function debtPosition(address user)
        external
        view
        returns (
            uint256 collateralALM,
            uint256 collateralValueUSD,
            uint256 owedStable,
            uint256 owedValueUSD,
            uint256 collateralRatioBps,
            uint256 healthFactor,
            bool liquidatable
        );
    function liquidationTriggerPrice(address user) external view returns (uint256 priceUSD);
    function maxRepayableForLiquidation(address user) external view returns (uint256);
    function borrowerEquityUSD(address user) external view returns (uint256);
    function borrowerEquityInVolatile(address user) external view returns (uint256);
}
