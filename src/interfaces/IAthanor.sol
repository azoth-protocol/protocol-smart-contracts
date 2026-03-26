// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

interface IAthanor {
    struct UserPosition {
        uint256 shares;
        uint256 equityUSD;
        uint256 proportionalDebt;
        uint256 proportionalCollateral;
    }

    function addCollateral(uint256 volatileAmount, address receiver) external returns (uint256 shares);
    function repayDebt(uint256 stableAmount, address receiver) external returns (uint256 shares);
    function getCollateralRatio() external view returns (uint256);
    function getUserPosition(address user) external view returns (UserPosition memory);
    function totalEquityUSD() external view returns (uint256);

    event CollateralAdded(address indexed caller, uint256 volatileAmount, uint256 sharesMinted);
    event DebtRepaid(address indexed caller, uint256 stableAmount, uint256 sharesMinted);
}
