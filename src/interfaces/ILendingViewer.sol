// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface ILendingViewer {
    /// @notice Return the price of one vault share in stable token units
    function sharePrice() external view returns (uint256);
    /// @notice Return total assets backing the lending vault
    function poolTotalAssets() external view returns (uint256);
    /// @notice Return stablecoins available for new borrows
    function availableToBorrow() external view returns (uint256);
    /// @notice Return current pool utilization in basis points
    function utilizationBps() external view returns (uint256);
    /// @notice Return total stablecoins deposited by liquidity providers
    function totalSupplied() external view returns (uint256);
    /// @notice Return total stablecoins currently lent out
    function totalBorrowed() external view returns (uint256);
    /// @notice Return total ALM tokens locked as collateral
    function totalCollateral() external view returns (uint256);
    /// @notice Return USD value of all locked collateral (WAD)
    function totalCollateralValueUSD() external view returns (uint256);
    /// @notice Return cumulative stable fees earned
    function cumulativeFeesEarned() external view returns (uint256);
    /// @notice Return pending unharvested fees from the ALM
    function unharvestableFees() external view returns (uint256 valueA, uint256 valueB, uint256 valueUSD);
    /// @notice Return the number of active debt positions (stub)
    function activeDebtCount() external view returns (uint256);
    /// @notice Preview how many stablecoins a share amount would redeem for
    function previewRedeem(uint256 shares) external view returns (uint256 usdc);
    /// @notice Preview how many shares a stable deposit would mint
    function previewSupply(uint256 usdc) external view returns (uint256 shares);
    /// @notice Return full debt position details including health factor and liquidation status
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
    /// @notice Return the volatile token price at which the user becomes liquidatable
    function liquidationTriggerPrice(address user) external view returns (uint256 priceUSD);
    /// @notice Return the max stable amount a liquidator can repay for this user
    function maxRepayableForLiquidation(address user) external view returns (uint256);
    /// @notice Return a borrower's net equity in USD (WAD)
    function borrowerEquityUSD(address user) external view returns (uint256);
    /// @notice Return a borrower's net equity denominated in volatile token units
    function borrowerEquityInVolatile(address user) external view returns (uint256);
}
