// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAzothHub {
    struct Stake {
        uint256 depositedVolatile;
        uint256 almHeld;
        uint256 stableDebt;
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

    function open(bytes32 poolId, uint256 volatileAmount, uint256 minALM) external;
    function close(bytes32 poolId, uint256 minVolatileOut) external;
    function reduce(bytes32 poolId, uint256 almToRemove, uint256 minVolatileOut) external;
    function topUp(bytes32 poolId, uint256 amountA, uint256 amountB) external;
    function payDown(bytes32 poolId, uint256 stableAmount) external;
    function liquidate(bytes32 poolId, address user, uint256 repayAmount) external;

    function stakes(address user, bytes32 poolId) external view returns (uint256 depositedVolatile, uint256 almHeld, uint256 stableDebt, uint48 openedAt);
    function poolTotalDepositsVolatile(bytes32 poolId) external view returns (uint256);
    function poolUserCount(bytes32 poolId) external view returns (uint256);
}
