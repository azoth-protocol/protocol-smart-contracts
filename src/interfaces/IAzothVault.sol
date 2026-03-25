// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IAzothVault {
    struct UserPosition {
        uint256 shares;
        uint256 equityUSD;
        uint256 proportionalDebt;
        uint256 proportionalCollateral;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 shares, address receiver) external returns (uint256 assets);
    function addCollateral(uint256 volatileAmount) external returns (uint256 shares);
    function repayDebt(uint256 stableAmount) external returns (uint256 shares);
    function getCollateralRatio() external view returns (uint256);
    function getUserPosition(address user) external view returns (UserPosition memory);

    event Deposited(address indexed caller, address indexed receiver, uint256 assets, uint256 shares);
    event Withdrawn(address indexed caller, address indexed receiver, uint256 assets, uint256 shares);
    event CollateralAdded(address indexed caller, uint256 volatileAmount, uint256 sharesMinted);
    event DebtRepaid(address indexed caller, uint256 stableAmount, uint256 sharesMinted);
}
