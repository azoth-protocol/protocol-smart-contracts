// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @dev Hub-only functions may also be called by the AzothVault, which encapsulates
///      the borrow-LP-lock cycle on behalf of Hub. Access control lives in the implementation.
interface IAzothCDP {
    event StableSupplied(address indexed supplier, uint256 amount, uint256 shares);
    event StableRedeemed(address indexed supplier, uint256 amount, uint256 shares);
    event DebtOpened(address indexed borrower, uint256 stableAmount);
    event DebtSettled(address indexed borrower, uint256 stableAmount, uint256 remaining);
    event CollateralLocked(address indexed borrower, uint256 almAmount, uint256 total);
    event CollateralUnlocked(address indexed borrower, uint256 almAmount, uint256 remaining);
    event CollateralBoosted(address indexed borrower, uint256 amtA, uint256 amtB, uint256 almMinted);
    event PositionSeized(address indexed borrower, address indexed liquidator, uint256 repaid, uint256 almTaken, uint256 debtLeft, uint256 collateralLeft);
    event BadDebt(address indexed borrower, uint256 amount);
    event FeesHarvested(uint256 feeA, uint256 feeB, uint256 stableEquivalent);

    /// @notice Borrow stablecoins against collateral for a user
    function openDebt(address user, uint256 stableAmount) external;
    /// @notice Lock ALM tokens as collateral for a user's debt position
    function lockCollateral(address user, uint256 almAmount) external;
    /// @notice Repay a user's outstanding stable debt
    function settleDebt(address user, uint256 stableAmount) external;
    /// @notice Release ALM collateral back to the caller
    function unlockCollateral(address user, uint256 almAmount) external;
    /// @notice Deposit token pair into ALM and add minted ALM as collateral
    function boostCollateral(address user, uint256 amtA, uint256 amtB) external returns (uint256 almMinted);
    /// @notice Liquidate an undercollateralized position, seizing ALM collateral
    function seize(address user, uint256 repayAmount) external returns (uint256 almTaken);
    /// @notice Collect accrued CDP fees from the ALM engine
    function harvestFees() external;
    /// @notice Pause all borrowing and collateral operations
    function pause() external;
    /// @notice Resume operations after a pause
    function unpause() external;

    // ERC4626 view functions
    /// @notice Return total assets backing the vault
    function totalAssets() external view returns (uint256);

    // State reads
    /// @notice Total stablecoins deposited by liquidity providers
    function poolDeposits() external view returns (uint256);
    /// @notice Total stablecoins currently lent out
    function poolBorrowed() external view returns (uint256);
    /// @notice Stablecoins available for new borrows
    function poolAvailable() external view returns (uint256);
    /// @notice Cumulative stable fees earned from CDP operations
    function earnedFeesStable() external view returns (uint256);
    /// @notice Cumulative volatile fees earned from CDP operations
    function earnedFeesVolatile() external view returns (uint256);
    /// @notice Total ALM tokens locked as collateral across all positions
    function totalCollateralALM() external view returns (uint256);
    /// @notice Total stable debt owed across all positions
    function totalOwedStable() external view returns (uint256);
}
