// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

interface IArcanum {
    struct BorrowerPosition {
        uint256 collateral; // ALM LP tokens posted
        uint256 debt; // Stables borrowed
    }

    // Supply side
    function supply(uint256 amount) external;
    function withdrawSupply(uint256 amount) external;
    function claimFees() external;

    // Borrow side
    function borrow(uint256 amount) external;
    function repay(uint256 amount) external;
    function postCollateral(uint256 almShares) external;
    function withdrawCollateral(uint256 almShares) external;

    // Fee distribution
    function notifyFees(uint256 stableFees, uint256 volatileFees) external;

    // Liquidation
    function liquidate(address borrower, uint256 debtToRepay) external;

    // CR verification
    function checkCR() external view;

    // Views
    function debtOf(address borrower) external view returns (uint256);
    function collateralOf(address borrower) external view returns (uint256);
    function collateralValueOf(address borrower) external view returns (uint256);
    function availableLiquidity() external view returns (uint256);
    function getCollateralRatio(address borrower) external view returns (uint256);
    function pendingStableFees(address supplier) external view returns (uint256);
    function pendingVolatileFees(address supplier) external view returns (uint256);

    // Events
    event Supplied(address indexed supplier, uint256 amount);
    event SupplyWithdrawn(address indexed supplier, uint256 amount);
    event Borrowed(address indexed borrower, uint256 amount);
    event Repaid(address indexed borrower, uint256 amount);
    event CollateralPosted(address indexed borrower, uint256 almShares);
    event CollateralWithdrawn(address indexed borrower, uint256 almShares);
    event StableFeesClaimed(address indexed supplier, uint256 amount);
    event VolatileFeesClaimed(address indexed supplier, uint256 amount);
    event Liquidated(address indexed borrower, address indexed liquidator, uint256 debtRepaid, uint256 collateralSeized);
}
