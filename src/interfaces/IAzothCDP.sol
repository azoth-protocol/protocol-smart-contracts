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

    function openDebt(address user, uint256 stableAmount) external;
    function lockCollateral(address user, uint256 almAmount) external;
    function settleDebt(address user, uint256 stableAmount) external;
    function unlockCollateral(address user, uint256 almAmount) external;
    function boostCollateral(address user, uint256 amtA, uint256 amtB) external returns (uint256 almMinted);
    function seize(address user, uint256 repayAmount) external returns (uint256 almTaken);
    function harvestFees() external;
    function pause() external;
    function unpause() external;

    // ERC4626 view functions
    function totalAssets() external view returns (uint256);

    // State reads
    function poolDeposits() external view returns (uint256);
    function poolBorrowed() external view returns (uint256);
    function poolAvailable() external view returns (uint256);
    function earnedFeesStable() external view returns (uint256);
    function totalCollateralALM() external view returns (uint256);
    function totalOwedStable() external view returns (uint256);
}
