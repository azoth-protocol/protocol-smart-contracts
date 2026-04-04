// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAzothVault {
    event VaultDeposit(address indexed user, uint256 volatileIn, uint256 stableBorrowed, uint256 almMinted, uint256 sharesMinted);
    event VaultWithdraw(address indexed user, uint256 sharesBurned, uint256 almUnlocked, uint256 debtRepaid, uint256 volatileOut);

    /// @notice Deposit volatile tokens on behalf of a user, borrow stable, add LP, and mint vault shares
    function depositFor(address user, uint256 volatileAmount, uint256 minShares) external returns (uint256 sharesMinted);

    /// @notice Withdraw by burning vault shares — removes LP, repays debt, returns volatile
    function withdrawFor(address user, uint256 shares, uint256 minVolatileOut) external returns (uint256 volatileOut);

    /// @notice Partial withdrawal
    function reduceFor(address user, uint256 shares, uint256 minVolatileOut) external returns (uint256 volatileOut);

    /// @notice Top up the vault position with additional volatile and/or stable
    function topUpFor(address user, uint256 volatileAmount, uint256 stableAmount) external returns (uint256 almMinted);

    /// @notice Pay down vault's aggregate debt with stable
    function payDownFor(address user, uint256 stableAmount) external;

    /// @notice Liquidate the vault's aggregate position
    function liquidateFor(address user, address liquidator, uint256 repayAmount) external returns (uint256 almSeized);

    // ─── Views ───────────────────────────────────────────────
    /// @notice Returns the vault's total net assets denominated in the volatile token
    function totalAssets() external view returns (uint256);
    /// @notice Returns the price of one vault share in WAD
    function sharePrice() external view returns (uint256);
    /// @notice Estimates shares minted for a given volatile deposit
    function previewDeposit(uint256 volatileAmount) external view returns (uint256 shares);
    /// @notice Estimates volatile tokens returned for burning shares
    function previewWithdraw(uint256 shares) external view returns (uint256 volatileOut);
    /// @notice Returns the total ALM tokens locked as collateral
    function totalCollateralALM() external view returns (uint256);
    /// @notice Returns the total stable debt owed by the vault
    function totalDebtStable() external view returns (uint256);
    /// @notice Returns the vault's aggregate health factor
    function healthFactor() external view returns (uint256);
    /// @notice Returns the pool ID this vault is associated with
    function poolId() external view returns (bytes32);
}
