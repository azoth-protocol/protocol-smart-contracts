// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAzothHub {
    struct Stake {
        uint256 depositedVolatile;
        uint256 vaultShares;
        uint48 openedAt;
    }

    event PositionOpened(address indexed user, bytes32 indexed poolId, uint256 volatileIn, uint256 stableBorrowed, uint256 almMinted);
    event PositionClosed(address indexed user, bytes32 indexed poolId, uint256 volatileOut, uint256 stableReturned, uint256 debtRepaid);
    event PositionReduced(
        address indexed user, bytes32 indexed poolId, uint256 almRemoved, uint256 volatileOut, uint256 debtRepaid, uint256 almRemaining, uint256 debtRemaining
    );
    event CollateralBoosted(address indexed user, bytes32 indexed poolId, uint256 amtA, uint256 amtB, uint256 almMinted);
    event DebtReduced(address indexed user, bytes32 indexed poolId, uint256 stableRepaid, uint256 debtRemaining);
    event LiquidationTriggered(address indexed user, bytes32 indexed poolId, address indexed liquidator, uint256 repaid, uint256 almSeized);
    event PoolLaunched(bytes32 indexed poolId, address uniPool, address engine, address lending);

    /// @notice Opens a new leveraged position by depositing volatile tokens
    function open(bytes32 poolId, uint256 volatileAmount, uint256 minALM) external;
    /// @notice Closes a position entirely, returning volatile to the user
    function close(bytes32 poolId, uint256 minVolatileOut) external;
    /// @notice Partially reduces a position by removing vault shares
    function reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut) external;
    /// @notice Adds volatile and/or stable collateral to an existing position
    function topUp(bytes32 poolId, uint256 amountA, uint256 amountB) external;
    /// @notice Repays stable debt on an existing position
    function payDown(bytes32 poolId, uint256 stableAmount) external;
    /// @notice Liquidates an undercollateralized position by repaying debt and seizing collateral
    function liquidate(bytes32 poolId, address user, uint256 repayAmount) external;

    /// @notice Returns stake details for a user in a specific pool
    function stakes(address user, bytes32 poolId) external view returns (uint256 depositedVolatile, uint256 vaultShares, uint48 openedAt);
    /// @notice Returns total volatile deposited across all users in a pool
    function poolTotalDepositsVolatile(bytes32 poolId) external view returns (uint256);
    /// @notice Returns the number of active users in a pool
    function poolUserCount(bytes32 poolId) external view returns (uint256);
}
