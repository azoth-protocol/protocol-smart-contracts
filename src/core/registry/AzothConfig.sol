// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { AccessControlUpgradeable } from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";

contract AzothConfig is Initializable, UUPSUpgradeable, AccessControlUpgradeable, PausableUpgradeable, IAzothConfig {
    // ─── Custom Errors ──────────────────────────────────────────
    error PoolExists();
    error TokenMismatch();
    error WideTickAlign();
    error BaseTickAlign();
    error LimitTickAlign();
    error WideGtBase();
    error BaseGtLimit();
    error WideWeightOOB();
    error OutOfBounds();
    error FeeOverflow();
    error ZeroAddr();
    error PoolNotFound();

    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    // ─── Global parameters ────────────────────────────────────────
    uint16 public override cdpFeeShareBps;
    uint16 public override protocolFeeShareBps;
    uint24 public override liquidationThresholdBps;
    uint16 public override liquidationBonusBps;
    uint16 public override maxLiquidationCloseBps;
    uint32 public override rebalanceCooldownSeconds;
    uint32 public override twapWindowSeconds;
    int24 public override maxTwapDeviationTicks;
    int24 public override minTickMovement;
    uint24 public override maxSwapSlippageBps;
    uint24 public override maxUtilizationBps;
    address public override treasury;
    address public override hub;

    // ─── Per-pool registry ────────────────────────────────────────
    mapping(bytes32 => PoolEntry) internal _pools;
    bytes32[] public poolList;
    mapping(address => bytes32) public override engineToPool;
    mapping(address => bytes32) public override lendingToPool;

    // ─── Keeper / swapper whitelists ──────────────────────────────
    mapping(address => bool) public override keeper;
    mapping(address => bool) public override swapRouter;

    uint256[35] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the config with default protocol parameters and grants admin roles
    function initialize(address admin) external initializer {
        __AccessControl_init();
        __Pausable_init();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, admin);

        // Set defaults
        cdpFeeShareBps = 1000; // 10%
        protocolFeeShareBps = 0; // 5%
        liquidationThresholdBps = 10300; // 103%
        liquidationBonusBps = 500; // 5%
        maxLiquidationCloseBps = 5000; // 50%
        rebalanceCooldownSeconds = 3600; // 1 hour
        twapWindowSeconds = 1800; // 30 min
        maxTwapDeviationTicks = 500;
        minTickMovement = 10;
        maxSwapSlippageBps = 100; // 1%
        maxUtilizationBps = 10000; // 90%
    }

    /// @notice Restricts UUPS upgrades to the UPGRADER_ROLE
    function _authorizeUpgrade(address) internal override onlyRole(UPGRADER_ROLE) { }

    // ─── Pool Registration ─────────────────────────────────────────
    /// @notice Registers a new pool with all contract addresses and tick-range parameters
    function registerPool(RegisterPoolParams calldata params) external override onlyRole(ADMIN_ROLE) returns (bytes32 poolId) {
        poolId = keccak256(abi.encodePacked(params.uniPool));
        if (_pools[poolId].uniPool != address(0)) revert PoolExists();

        IUniswapV3Pool pool = IUniswapV3Pool(params.uniPool);
        address token0 = pool.token0();
        address token1 = pool.token1();
        int24 tickSpacing = pool.tickSpacing();

        if (!((params.volatile == token0 && params.stable == token1) || (params.volatile == token1 && params.stable == token0))) revert TokenMismatch();

        if (params.wideRangeTicks % tickSpacing != 0) revert WideTickAlign();
        if (params.baseRangeTicks % tickSpacing != 0) revert BaseTickAlign();
        if (params.limitRangeTicks % tickSpacing != 0) revert LimitTickAlign();
        if (params.wideRangeTicks <= params.baseRangeTicks) revert WideGtBase();
        if (params.baseRangeTicks <= params.limitRangeTicks) revert BaseGtLimit();
        if (params.wideWeightBps > 10000) revert WideWeightOOB();

        PoolEntry storage p = _pools[poolId];
        p.engine = params.engine;
        p.lending = params.lending;
        p.engineViewer = params.engineViewer;
        p.lendingViewer = params.lendingViewer;
        p.vault = params.vault;
        p.uniPool = params.uniPool;
        p.volatile = params.volatile;
        p.stable = params.stable;
        p.feedVolatile = params.feedVolatile;
        p.feedStable = params.feedStable;
        p.decimalsVolatile = IERC20Metadata(params.volatile).decimals();
        p.decimalsStable = IERC20Metadata(params.stable).decimals();
        p.tickSpacing = tickSpacing;
        p.wideRangeTicks = params.wideRangeTicks;
        p.baseRangeTicks = params.baseRangeTicks;
        p.limitRangeTicks = params.limitRangeTicks;
        p.wideWeightBps = params.wideWeightBps;
        p.live = true;

        poolList.push(poolId);
        engineToPool[params.engine] = poolId;
        lendingToPool[params.lending] = poolId;

        emit PoolRegistered(poolId, params.uniPool, params.engine, params.lending, params.volatile, params.stable);
    }

    // ─── Setters ───────────────────────────────────────────────────
    /// @notice Sets the fee share (in bps) directed to CDP suppliers
    function setCdpFeeShareBps(uint16 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        if (uint256(v) + protocolFeeShareBps > 10000) revert FeeOverflow();
        uint256 old = cdpFeeShareBps;
        cdpFeeShareBps = v;
        emit ParamUpdated("cdpFeeShareBps", old, v);
    }

    /// @notice Sets the fee share (in bps) directed to the protocol treasury
    function setProtocolFeeShareBps(uint16 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        if (uint256(cdpFeeShareBps) + v > 10000) revert FeeOverflow();
        uint256 old = protocolFeeShareBps;
        protocolFeeShareBps = v;
        emit ParamUpdated("protocolFeeShareBps", old, v);
    }

    /// @notice Sets the collateral-ratio threshold (in bps) below which positions are liquidatable
    function setLiquidationThresholdBps(uint24 v) external override onlyRole(ADMIN_ROLE) {
        uint256 old = liquidationThresholdBps;
        liquidationThresholdBps = v;
        emit ParamUpdated("liquidationThresholdBps", old, v);
    }

    /// @notice Sets the bonus (in bps) awarded to liquidators
    function setLiquidationBonusBps(uint16 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        uint256 old = liquidationBonusBps;
        liquidationBonusBps = v;
        emit ParamUpdated("liquidationBonusBps", old, v);
    }

    /// @notice Sets the max percentage (in bps) of debt repayable in a single liquidation
    function setMaxLiquidationCloseBps(uint16 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        uint256 old = maxLiquidationCloseBps;
        maxLiquidationCloseBps = v;
        emit ParamUpdated("maxLiquidationCloseBps", old, v);
    }

    /// @notice Sets the minimum cooldown (in seconds) between ALM rebalances
    function setRebalanceCooldownSeconds(uint32 v) external override onlyRole(ADMIN_ROLE) {
        uint256 old = rebalanceCooldownSeconds;
        rebalanceCooldownSeconds = v;
        emit ParamUpdated("rebalanceCooldownSeconds", old, v);
    }

    /// @notice Sets the TWAP observation window (in seconds)
    function setTwapWindowSeconds(uint32 v) external override onlyRole(ADMIN_ROLE) {
        uint256 old = twapWindowSeconds;
        twapWindowSeconds = v;
        emit ParamUpdated("twapWindowSeconds", old, v);
    }

    /// @notice Sets the maximum allowed tick deviation between spot and TWAP
    function setMaxTwapDeviationTicks(int24 v) external override onlyRole(ADMIN_ROLE) {
        uint256 old = uint256(uint24(maxTwapDeviationTicks));
        maxTwapDeviationTicks = v;
        emit ParamUpdated("maxTwapDeviationTicks", old, uint256(uint24(v)));
    }

    /// @notice Sets the minimum tick movement required to trigger a rebalance
    function setMinTickMovement(int24 v) external override onlyRole(ADMIN_ROLE) {
        uint256 old = uint256(uint24(minTickMovement));
        minTickMovement = v;
        emit ParamUpdated("minTickMovement", old, uint256(uint24(v)));
    }

    /// @notice Sets the maximum slippage (in bps) allowed during rebalance swaps
    function setMaxSwapSlippageBps(uint24 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        uint256 old = maxSwapSlippageBps;
        maxSwapSlippageBps = v;
        emit ParamUpdated("maxSwapSlippageBps", old, v);
    }

    /// @notice Sets the maximum CDP utilization rate (in bps)
    function setMaxUtilizationBps(uint24 v) external override onlyRole(ADMIN_ROLE) {
        if (v > 10000) revert OutOfBounds();
        uint256 old = maxUtilizationBps;
        maxUtilizationBps = v;
        emit ParamUpdated("maxUtilizationBps", old, v);
    }

    /// @notice Sets the protocol treasury address
    function setTreasury(address v) external override onlyRole(ADMIN_ROLE) {
        if (v == address(0)) revert ZeroAddr();
        uint256 old = uint256(uint160(treasury));
        treasury = v;
        emit ParamUpdated("treasury", old, uint256(uint160(v)));
    }

    /// @notice Sets the Hub contract address (the single entry point for user operations)
    function setHub(address v) external override onlyRole(ADMIN_ROLE) {
        if (v == address(0)) revert ZeroAddr();
        uint256 old = uint256(uint160(hub));
        hub = v;
        emit ParamUpdated("hub", old, uint256(uint160(v)));
    }

    /// @notice Enables or disables a pool
    function setPoolLive(bytes32 pid, bool v) external override onlyRole(ADMIN_ROLE) {
        if (_pools[pid].uniPool == address(0)) revert PoolNotFound();
        _pools[pid].live = v;
        emit PoolStatusChanged(pid, v);
    }

    /// @notice Updates a pool's wide, base, and limit tick ranges (must respect spacing and ordering)
    function setPoolRanges(bytes32 pid, int24 wide, int24 base, int24 limit) external override onlyRole(ADMIN_ROLE) {
        PoolEntry storage p = _pools[pid];
        if (p.uniPool == address(0)) revert PoolNotFound();
        int24 ts = p.tickSpacing;
        if (wide % ts != 0) revert WideTickAlign();
        if (base % ts != 0) revert BaseTickAlign();
        if (limit % ts != 0) revert LimitTickAlign();
        if (wide <= base) revert WideGtBase();
        if (base <= limit) revert BaseGtLimit();
        p.wideRangeTicks = wide;
        p.baseRangeTicks = base;
        p.limitRangeTicks = limit;
    }

    /// @notice Sets the wide-range liquidity weight (in bps) for a pool
    function setPoolWideWeight(bytes32 pid, uint24 v) external override onlyRole(ADMIN_ROLE) {
        if (_pools[pid].uniPool == address(0)) revert PoolNotFound();
        if (v > 10000) revert OutOfBounds();
        _pools[pid].wideWeightBps = v;
    }

    /// @notice Updates the Chainlink price feed addresses for a pool's volatile and stable tokens
    function setPoolFeeds(bytes32 pid, address fVol, address fStab) external override onlyRole(ADMIN_ROLE) {
        if (_pools[pid].uniPool == address(0)) revert PoolNotFound();
        _pools[pid].feedVolatile = fVol;
        _pools[pid].feedStable = fStab;
    }

    /// @notice Sets the vault contract address for a pool
    function setPoolVault(bytes32 pid, address v) external override onlyRole(ADMIN_ROLE) {
        if (_pools[pid].uniPool == address(0)) revert PoolNotFound();
        _pools[pid].vault = v;
    }

    /// @notice Sets the engine viewer and lending viewer addresses for a pool
    function setPoolViewers(bytes32 pid, address ev, address lv) external override onlyRole(ADMIN_ROLE) {
        if (_pools[pid].uniPool == address(0)) revert PoolNotFound();
        _pools[pid].engineViewer = ev;
        _pools[pid].lendingViewer = lv;
    }

    /// @notice Adds or removes a keeper address from the whitelist
    function setKeeper(address k, bool v) external override onlyRole(ADMIN_ROLE) {
        keeper[k] = v;
        emit KeeperSet(k, v);
    }

    /// @notice Adds or removes a swap router address from the whitelist
    function setSwapRouter(address r, bool v) external override onlyRole(ADMIN_ROLE) {
        swapRouter[r] = v;
        emit SwapRouterSet(r, v);
    }

    // ─── Read Functions ────────────────────────────────────────────
    /// @notice Returns the full pool entry for a given pool ID
    function getPool(bytes32 pid) external view override returns (PoolEntry memory) {
        return _pools[pid];
    }

    /// @notice Returns the total number of registered pools
    function getPoolCount() external view override returns (uint256) {
        return poolList.length;
    }

    /// @notice Returns the pool ID at a given index in the pool list
    function getPoolIdAt(uint256 index) external view override returns (bytes32) {
        return poolList[index];
    }

    /// @notice Returns all registered pool IDs
    function getAllPoolIds() external view override returns (bytes32[] memory) {
        return poolList;
    }

    /// @notice Returns whether a pool is currently active
    function isPoolLive(bytes32 pid) external view override returns (bool) {
        return _pools[pid].live;
    }

    // ─── Pause ─────────────────────────────────────────────────────
    /// @notice Pauses the config contract — callable by guardians
    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    /// @notice Unpauses the config contract — only callable by admins
    function unpause() external onlyRole(ADMIN_ROLE) {
        _unpause();
    }
}
