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
    function cdpFeeShareBps() external view returns (uint16);
    function protocolFeeShareBps() external view returns (uint16);
    function liquidationThresholdBps() external view returns (uint24);
    function liquidationBonusBps() external view returns (uint16);
    function maxLiquidationCloseBps() external view returns (uint16);
    function rebalanceCooldownSeconds() external view returns (uint32);
    function twapWindowSeconds() external view returns (uint32);
    function maxTwapDeviationTicks() external view returns (int24);
    function minTickMovement() external view returns (int24);
    function maxSwapSlippageBps() external view returns (uint24);
    function maxUtilizationBps() external view returns (uint24);
    function treasury() external view returns (address);
    function hub() external view returns (address);

    // Setters
    function setCdpFeeShareBps(uint16 v) external;
    function setProtocolFeeShareBps(uint16 v) external;
    function setLiquidationThresholdBps(uint24 v) external;
    function setLiquidationBonusBps(uint16 v) external;
    function setMaxLiquidationCloseBps(uint16 v) external;
    function setRebalanceCooldownSeconds(uint32 v) external;
    function setTwapWindowSeconds(uint32 v) external;
    function setMaxTwapDeviationTicks(int24 v) external;
    function setMinTickMovement(int24 v) external;
    function setMaxSwapSlippageBps(uint24 v) external;
    function setMaxUtilizationBps(uint24 v) external;
    function setTreasury(address v) external;
    function setHub(address v) external;
    function setPoolLive(bytes32 pid, bool v) external;
    function setPoolRanges(bytes32 pid, int24 wide, int24 base, int24 limit) external;
    function setPoolWideWeight(bytes32 pid, uint24 v) external;
    function setPoolFeeds(bytes32 pid, address fVol, address fStab) external;
    function setPoolVault(bytes32 pid, address v) external;
    function setPoolViewers(bytes32 pid, address ev, address lv) external;
    function setKeeper(address k, bool v) external;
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

    function registerPool(RegisterPoolParams calldata params) external returns (bytes32 poolId);

    // Read functions
    function getPool(bytes32 pid) external view returns (PoolEntry memory);
    function getPoolCount() external view returns (uint256);
    function getPoolIdAt(uint256 index) external view returns (bytes32);
    function getAllPoolIds() external view returns (bytes32[] memory);
    function isPoolLive(bytes32 pid) external view returns (bool);
    function keeper(address) external view returns (bool);
    function swapRouter(address) external view returns (bool);
    function engineToPool(address) external view returns (bytes32);
    function lendingToPool(address) external view returns (bytes32);
}
