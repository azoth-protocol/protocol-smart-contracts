// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

interface IAthanor {
    struct UserPosition {
        uint256 shares;
        uint256 equityUSD;
        uint256 proportionalDebt;
        uint256 proportionalCollateral;
    }

    function addCollateral(uint256 volatileAmount, uint256 stableAmount, address receiver) external returns (uint256 shares);
    function repayDebt(uint256 stableAmount, address receiver) external returns (uint256 shares);
    function getCollateralRatio() external view returns (uint256);
    function getUserPosition(address user) external view returns (UserPosition memory);
    function totalEquityUSD() external view returns (uint256);

    /// @dev Emitted alongside ERC-4626 Deposit/Withdraw events to provide share prices for indexing.
    /// @param vaultSharePrice  1 vault share in volatile tokens (WAD). 0 if totalSupply is 0.
    /// @param almSharePriceUSD 1 ALM LP share value in USD (WAD). 0 if ALM supply is 0.
    event PriceSnapshot(uint256 vaultSharePrice, uint256 almSharePriceUSD);

    event CollateralAdded(address indexed caller, uint256 volatileAmount, uint256 stableAmount, uint256 sharesMinted);
    event DebtRepaid(address indexed caller, uint256 stableAmount, uint256 sharesMinted);
}
