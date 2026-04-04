// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IAzothConfig {
    struct PoolEntry {
        address engine;
        address lending;
        address engineViewer;
        address lendingViewer;
        address vault;
        address uniPool;
        address volatile;
        address stable;
        address feedVolatile;
        address feedStable;
        uint8 decimalsVolatile;
        uint8 decimalsStable;
        int24 tickSpacing;
        int24 wideRangeTicks;
        int24 baseRangeTicks;
        int24 limitRangeTicks;
        uint24 wideWeightBps;
        bool live;
    }

    // Events
    event PoolRegistered(bytes32 indexed poolId, address uniPool, address engine, address lending, address volatile, address stable);
    event PoolStatusChanged(bytes32 indexed poolId, bool live);
    event ParamUpdated(string indexed name, uint256 prev, uint256 next);
    event KeeperSet(address indexed keeper, bool active);
    event SwapRouterSet(address indexed router, bool active);

    // Global params reads
    /// @notice Fee share directed to CDP suppliers (in bps)
    function cdpFeeShareBps() external view returns (uint16);
    /// @notice Fee share directed to protocol treasury (in bps)
    function protocolFeeShareBps() external view returns (uint16);
    /// @notice Collateral-ratio threshold for liquidation (in bps)
    function liquidationThresholdBps() external view returns (uint24);
    /// @notice Bonus awarded to liquidators (in bps)
    function liquidationBonusBps() external view returns (uint16);
    /// @notice Max debt closeable per liquidation (in bps)
    function maxLiquidationCloseBps() external view returns (uint16);
    /// @notice Minimum seconds between ALM rebalances
    function rebalanceCooldownSeconds() external view returns (uint32);
    /// @notice TWAP observation window in seconds
    function twapWindowSeconds() external view returns (uint32);
    /// @notice Max allowed tick deviation between spot and TWAP
    function maxTwapDeviationTicks() external view returns (int24);
    /// @notice Minimum tick movement to trigger rebalance
    function minTickMovement() external view returns (int24);
    /// @notice Max slippage during rebalance swaps (in bps)
    function maxSwapSlippageBps() external view returns (uint24);
    /// @notice Max CDP utilization rate (in bps)
    function maxUtilizationBps() external view returns (uint24);
    /// @notice Protocol treasury address
    function treasury() external view returns (address);
    /// @notice Hub contract address
    function hub() external view returns (address);

    // Setters
    /// @notice Sets the CDP fee share in bps
    function setCdpFeeShareBps(uint16 v) external;
    /// @notice Sets the protocol fee share in bps
    function setProtocolFeeShareBps(uint16 v) external;
    /// @notice Sets the liquidation threshold in bps
    function setLiquidationThresholdBps(uint24 v) external;
    /// @notice Sets the liquidation bonus in bps
    function setLiquidationBonusBps(uint16 v) external;
    /// @notice Sets the max liquidation close factor in bps
    function setMaxLiquidationCloseBps(uint16 v) external;
    /// @notice Sets the rebalance cooldown in seconds
    function setRebalanceCooldownSeconds(uint32 v) external;
    /// @notice Sets the TWAP window in seconds
    function setTwapWindowSeconds(uint32 v) external;
    /// @notice Sets the max TWAP deviation in ticks
    function setMaxTwapDeviationTicks(int24 v) external;
    /// @notice Sets the min tick movement for rebalance
    function setMinTickMovement(int24 v) external;
    /// @notice Sets the max swap slippage in bps
    function setMaxSwapSlippageBps(uint24 v) external;
    /// @notice Sets the max utilization rate in bps
    function setMaxUtilizationBps(uint24 v) external;
    /// @notice Sets the treasury address
    function setTreasury(address v) external;
    /// @notice Sets the hub address
    function setHub(address v) external;
    /// @notice Enables or disables a pool
    function setPoolLive(bytes32 pid, bool v) external;
    /// @notice Updates pool tick ranges (wide, base, limit)
    function setPoolRanges(bytes32 pid, int24 wide, int24 base, int24 limit) external;
    /// @notice Sets the wide-range liquidity weight for a pool
    function setPoolWideWeight(bytes32 pid, uint24 v) external;
    /// @notice Updates Chainlink price feeds for a pool
    function setPoolFeeds(bytes32 pid, address fVol, address fStab) external;
    /// @notice Sets the vault address for a pool
    function setPoolVault(bytes32 pid, address v) external;
    /// @notice Sets the engine and lending viewer addresses for a pool
    function setPoolViewers(bytes32 pid, address ev, address lv) external;
    /// @notice Adds or removes a keeper
    function setKeeper(address k, bool v) external;
    /// @notice Adds or removes a swap router
    function setSwapRouter(address r, bool v) external;

    // Pool registration
    struct RegisterPoolParams {
        address uniPool;
        address volatile;
        address stable;
        address engine;
        address lending;
        address engineViewer;
        address lendingViewer;
        address vault;
        address feedVolatile;
        address feedStable;
        int24 wideRangeTicks;
        int24 baseRangeTicks;
        int24 limitRangeTicks;
        uint24 wideWeightBps;
    }

    /// @notice Registers a new pool with all contract addresses and parameters
    function registerPool(RegisterPoolParams calldata params) external returns (bytes32 poolId);

    // Read functions
    /// @notice Returns the full pool entry for a pool ID
    function getPool(bytes32 pid) external view returns (PoolEntry memory);
    /// @notice Returns the total number of registered pools
    function getPoolCount() external view returns (uint256);
    /// @notice Returns the pool ID at a given index
    function getPoolIdAt(uint256 index) external view returns (bytes32);
    /// @notice Returns all registered pool IDs
    function getAllPoolIds() external view returns (bytes32[] memory);
    /// @notice Returns whether a pool is active
    function isPoolLive(bytes32 pid) external view returns (bool);
    /// @notice Returns whether an address is a whitelisted keeper
    function keeper(address) external view returns (bool);
    /// @notice Returns whether an address is a whitelisted swap router
    function swapRouter(address) external view returns (bool);
    /// @notice Maps an engine address to its pool ID
    function engineToPool(address) external view returns (bytes32);
    /// @notice Maps a lending address to its pool ID
    function lendingToPool(address) external view returns (bytes32);
}
