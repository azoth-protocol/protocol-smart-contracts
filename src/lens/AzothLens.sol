// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IQuintessence } from "../interfaces/IQuintessence.sol";
import { IAthanor } from "../interfaces/IAthanor.sol";
import { ITransmuter } from "../interfaces/ITransmuter.sol";
import { IArcanum } from "../interfaces/IArcanum.sol";
import { IPythia } from "../interfaces/IPythia.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { PositionKey } from "@uniswap/v3-periphery/contracts/libraries/PositionKey.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

interface IAthanorFull {
    function asset() external view returns (address);
    function stableAsset() external view returns (address);
    function alm() external view returns (address);
    function cdp() external view returns (address);
    function oracle() external view returns (address);
    function totalAssets() external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function getCollateralRatio() external view returns (uint256);
    function getUserPosition(address user) external view returns (IAthanor.UserPosition memory);
    function totalEquityUSD() external view returns (uint256);
    function stableDecimals() external view returns (uint8);
    function maxDeposit(address) external view returns (uint256);
    function previewDeposit(uint256 assets) external view returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function internalSlippageBps() external view returns (uint256);
}

/// @title AzothLens — Read-only aggregator for the entire Azoth protocol
/// @notice Single contract with pure/view functions that pulls data from all protocol
///         contracts. Designed for off-chain consumption (UI, analytics, monitoring).
///         No state, no ownership, no upgrades — deploy once and use forever.
contract AzothLens {
    IQuintessence public immutable quintessence;

    constructor(address _quintessence) {
        quintessence = IQuintessence(_quintessence);
    }

    // ═══════════════════════════════════════════════════════════
    //                     RETURN STRUCTS
    // ═══════════════════════════════════════════════════════════

    struct PoolOverview {
        uint256 poolId;
        bool active;
        address vault;
        address volatileAsset;
        address stableAsset;
        string volatileSymbol;
        string stableSymbol;
        uint8 volatileDecimals;
        uint8 stableDecimals;
        // Vault
        uint256 totalAssets;
        uint256 totalShares;
        uint256 totalEquityUSD;
        uint256 collateralRatio;
        uint256 maxDeposit;
        // ALM
        address almAddress;
        address uniPool;
        uint24 poolFee;
        uint256 almTotalSupply;
        uint256 almTotal0;
        uint256 almTotal1;
        int24[2][3] positions;
        // Fees
        uint256 claimedFees0;
        uint256 claimedFees1;
        uint256 unclaimedFees0;
        uint256 unclaimedFees1;
        // CDP
        address cdpAddress;
        uint256 totalSupplied;
        uint256 totalBorrowed;
        uint256 availableLiquidity;
        uint256 liquidationCR;
        uint256 liquidationBonus;
    }

    struct StrategyConfig {
        int24 wideLowerThreshold;
        int24 wideUpperThreshold;
        int24 baseLowerThreshold;
        int24 baseUpperThreshold;
        int24 limitLowerThreshold;
        int24 limitUpperThreshold;
        uint24 wideRangeWeight;
        uint24 cdpFeeShare;
        uint32 rebalancePeriod;
        int24 maxTwapDeviation;
        uint32 twapDuration;
        uint256 maxTotalSupply;
        int24 lastTick;
        uint40 lastRebalanceTimestamp;
    }

    struct UserPoolPosition {
        uint256 poolId;
        address vault;
        string volatileSymbol;
        uint256 shares;
        uint256 equityUSD;
        uint256 proportionalDebt;
        uint256 proportionalCollateral;
        uint256 redeemableAssets;
    }

    struct SupplierPosition {
        uint256 poolId;
        address cdp;
        uint256 supplied;
        uint256 pendingStableFees;
        uint256 pendingVolatileFees;
    }

    struct PositionBreakdown {
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 amount0;
        uint256 amount1;
    }

    struct FullPoolData {
        PoolOverview overview;
        StrategyConfig strategy;
        // Per-position breakdown: [wide, base, limit]
        PositionBreakdown wide;
        PositionBreakdown base;
        PositionBreakdown limit;
        // Oracle
        uint256 volatilePrice;
        uint256 stablePrice;
        // Exchange rates
        uint256 vaultSharePrice; // 1 vault share = X volatile tokens (WAD)
        uint256 almSharePriceUSD; // 1 ALM share value in USD (WAD)
    }

    struct UserPortfolio {
        UserPoolPosition[] vaultPositions;
        SupplierPosition[] supplyPositions;
    }

    // ═══════════════════════════════════════════════════════════
    //                    PROTOCOL-WIDE VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Number of registered pools.
    function getPoolCount() external view returns (uint256) {
        return quintessence.poolCount();
    }

    /// @notice Overview of all pools in one call.
    function getAllPools() external view returns (PoolOverview[] memory pools) {
        uint256 count = quintessence.poolCount();
        pools = new PoolOverview[](count);
        for (uint256 i; i < count; i++) {
            pools[i] = getPoolOverview(i);
        }
    }

    /// @notice Overview for a single pool.
    function getPoolOverview(uint256 poolId) public view returns (PoolOverview memory o) {
        IQuintessence.PoolInfo memory info = quintessence.getPool(poolId);
        IAthanorFull vault = IAthanorFull(info.vault);

        o.poolId = poolId;
        o.active = info.active;
        o.vault = info.vault;
        o.volatileAsset = vault.asset();
        o.stableAsset = vault.stableAsset();
        o.volatileSymbol = IERC20Metadata(o.volatileAsset).symbol();
        o.stableSymbol = IERC20Metadata(o.stableAsset).symbol();
        o.volatileDecimals = IERC20Metadata(o.volatileAsset).decimals();
        o.stableDecimals = vault.stableDecimals();

        o.totalAssets = vault.totalAssets();
        o.totalShares = vault.totalSupply();
        o.totalEquityUSD = vault.totalEquityUSD();
        o.collateralRatio = vault.getCollateralRatio();
        o.maxDeposit = vault.maxDeposit(address(0));

        // ALM data
        o.almAddress = vault.alm();
        ITransmuter alm = ITransmuter(o.almAddress);
        IUniswapV3Pool uniPool = alm.pool();
        o.uniPool = address(uniPool);
        o.poolFee = uniPool.fee();
        o.almTotalSupply = IERC20(o.almAddress).totalSupply();
        (o.almTotal0, o.almTotal1) = alm.getTotalAmounts();
        o.positions = alm.getPositions();

        // Fee data
        o.claimedFees0 = alm.totalFeesCollected0();
        o.claimedFees1 = alm.totalFeesCollected1();
        (o.unclaimedFees0, o.unclaimedFees1) = _getUnclaimedFees(uniPool, o.almAddress, o.positions);

        // CDP data
        o.cdpAddress = vault.cdp();
        IArcanum cdp = IArcanum(o.cdpAddress);
        o.totalSupplied = _totalSupplied(o.cdpAddress);
        o.totalBorrowed = _totalBorrowed(o.cdpAddress);
        o.availableLiquidity = cdp.availableLiquidity();
        o.liquidationCR = _liquidationCR(o.cdpAddress);
        o.liquidationBonus = _liquidationBonus(o.cdpAddress);
    }

    /// @notice Full data for a single pool including strategy config, per-position breakdown, and oracle prices.
    function getFullPoolData(uint256 poolId) external view returns (FullPoolData memory data) {
        data.overview = getPoolOverview(poolId);
        data.strategy = getStrategyConfig(poolId);

        IPythia oracle = IPythia(IAthanorFull(data.overview.vault).oracle());
        data.volatilePrice = oracle.getPrice(data.overview.volatileAsset);
        data.stablePrice = oracle.getPrice(data.overview.stableAsset);

        // Per-position token breakdown
        IUniswapV3Pool uniPool = IUniswapV3Pool(data.overview.uniPool);
        (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
        int24[2][3] memory pos = data.overview.positions;

        data.wide = _positionBreakdown(uniPool, data.overview.almAddress, pos[0][0], pos[0][1], sqrtPriceX96);
        data.base = _positionBreakdown(uniPool, data.overview.almAddress, pos[1][0], pos[1][1], sqrtPriceX96);
        data.limit = _positionBreakdown(uniPool, data.overview.almAddress, pos[2][0], pos[2][1], sqrtPriceX96);

        // Vault share price: 1 share → volatile tokens (WAD precision)
        if (data.overview.totalShares > 0) {
            data.vaultSharePrice = (data.overview.totalAssets * 1e18) / data.overview.totalShares;
        }

        // ALM share price in USD: (total0 * price0 + total1 * price1) / almTotalSupply
        if (data.overview.almTotalSupply > 0) {
            uint256 value0USD = (data.overview.almTotal0 * data.volatilePrice) / (10 ** data.overview.volatileDecimals);
            uint256 value1USD = (data.overview.almTotal1 * data.stablePrice) / (10 ** data.overview.stableDecimals);
            data.almSharePriceUSD = (value0USD + value1USD) * 1e18 / data.overview.almTotalSupply;
        }
    }

    /// @notice Strategy configuration for a pool's ALM.
    function getStrategyConfig(uint256 poolId) public view returns (StrategyConfig memory s) {
        IQuintessence.PoolInfo memory info = quintessence.getPool(poolId);
        IAthanorFull vault = IAthanorFull(info.vault);
        ITransmuter alm = ITransmuter(vault.alm());
        ITransmuter.ALMConfig memory c = alm.getConfig();

        s.wideLowerThreshold = c.wideLowerThreshold;
        s.wideUpperThreshold = c.wideUpperThreshold;
        s.baseLowerThreshold = c.baseLowerThreshold;
        s.baseUpperThreshold = c.baseUpperThreshold;
        s.limitLowerThreshold = c.limitLowerThreshold;
        s.limitUpperThreshold = c.limitUpperThreshold;
        s.wideRangeWeight = c.wideRangeWeight;
        s.cdpFeeShare = c.cdpFeeShare;
        s.rebalancePeriod = c.period;
        s.maxTwapDeviation = c.maxTwapDeviation;
        s.twapDuration = c.twapDuration;
        s.maxTotalSupply = c.maxTotalSupply;
        s.lastTick = c.lastTick;
        s.lastRebalanceTimestamp = c.lastRebalanceTimestamp;
    }

    // ═══════════════════════════════════════════════════════════
    //                       USER VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Get a user's vault position in a specific pool.
    function getUserPosition(uint256 poolId, address user) public view returns (UserPoolPosition memory pos) {
        IQuintessence.PoolInfo memory info = quintessence.getPool(poolId);
        IAthanorFull vault = IAthanorFull(info.vault);

        pos.poolId = poolId;
        pos.vault = info.vault;
        pos.volatileSymbol = IERC20Metadata(vault.asset()).symbol();

        IAthanor.UserPosition memory up = vault.getUserPosition(user);
        pos.shares = up.shares;
        pos.equityUSD = up.equityUSD;
        pos.proportionalDebt = up.proportionalDebt;
        pos.proportionalCollateral = up.proportionalCollateral;

        if (up.shares > 0) {
            pos.redeemableAssets = vault.previewRedeem(up.shares);
        }
    }

    /// @notice Get a user's supply position in a specific pool's CDP.
    function getSupplierPosition(uint256 poolId, address user) public view returns (SupplierPosition memory pos) {
        IQuintessence.PoolInfo memory info = quintessence.getPool(poolId);
        address cdpAddr = IAthanorFull(info.vault).cdp();

        pos.poolId = poolId;
        pos.cdp = cdpAddr;
        pos.supplied = _suppliedAmount(cdpAddr, user);
        pos.pendingStableFees = IArcanum(cdpAddr).pendingStableFees(user);
        pos.pendingVolatileFees = IArcanum(cdpAddr).pendingVolatileFees(user);
    }

    /// @notice Full portfolio for a user across all pools (vault + supply positions).
    function getUserPortfolio(address user) external view returns (UserPortfolio memory portfolio) {
        uint256 count = quintessence.poolCount();

        // First pass: count non-zero positions
        uint256 vaultCount;
        uint256 supplyCount;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            IAthanorFull vault = IAthanorFull(info.vault);
            if (vault.balanceOf(user) > 0) vaultCount++;
            address cdpAddr = vault.cdp();
            if (_suppliedAmount(cdpAddr, user) > 0) supplyCount++;
        }

        // Second pass: populate
        portfolio.vaultPositions = new UserPoolPosition[](vaultCount);
        portfolio.supplyPositions = new SupplierPosition[](supplyCount);

        uint256 vi;
        uint256 si;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            IAthanorFull vault = IAthanorFull(info.vault);

            if (vault.balanceOf(user) > 0) {
                portfolio.vaultPositions[vi++] = getUserPosition(i, user);
            }
            address cdpAddr = vault.cdp();
            if (_suppliedAmount(cdpAddr, user) > 0) {
                portfolio.supplyPositions[si++] = getSupplierPosition(i, user);
            }
        }
    }

    /// @notice Returns all active vault positions for a user across every registered pool.
    ///         Only pools where the user holds shares (> 0) are included.
    function getActiveVaultPositions(address user) external view returns (UserPoolPosition[] memory positions) {
        uint256 count = quintessence.poolCount();
        uint256 activeCount;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            if (IAthanorFull(info.vault).balanceOf(user) > 0) activeCount++;
        }
        positions = new UserPoolPosition[](activeCount);
        uint256 idx;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            if (IAthanorFull(info.vault).balanceOf(user) > 0) {
                positions[idx++] = getUserPosition(i, user);
            }
        }
    }

    /// @notice Returns all active CDP supply positions for a user across every registered pool.
    ///         Only pools where the user has supplied stables (> 0) are included.
    function getActiveCDPPositions(address user) external view returns (SupplierPosition[] memory positions) {
        uint256 count = quintessence.poolCount();
        uint256 activeCount;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            address cdpAddr = IAthanorFull(info.vault).cdp();
            if (_suppliedAmount(cdpAddr, user) > 0) activeCount++;
        }
        positions = new SupplierPosition[](activeCount);
        uint256 idx;
        for (uint256 i; i < count; i++) {
            IQuintessence.PoolInfo memory info = quintessence.getPool(i);
            address cdpAddr = IAthanorFull(info.vault).cdp();
            if (_suppliedAmount(cdpAddr, user) > 0) {
                positions[idx++] = getSupplierPosition(i, user);
            }
        }
    }

    /// @notice Batch query: get vault positions for a user across specific pools.
    function getUserPositions(uint256[] calldata poolIds, address user) external view returns (UserPoolPosition[] memory positions) {
        positions = new UserPoolPosition[](poolIds.length);
        for (uint256 i; i < poolIds.length; i++) {
            positions[i] = getUserPosition(poolIds[i], user);
        }
    }

    /// @notice Batch query: get supplier positions for a user across specific pools.
    function getSupplierPositions(uint256[] calldata poolIds, address user) external view returns (SupplierPosition[] memory positions) {
        positions = new SupplierPosition[](poolIds.length);
        for (uint256 i; i < poolIds.length; i++) {
            positions[i] = getSupplierPosition(poolIds[i], user);
        }
    }

    // ═══════════════════════════════════════════════════════════
    //                   ORACLE / PRICE VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Get current prices for a pool's token pair.
    function getPoolPrices(uint256 poolId) external view returns (uint256 volatilePrice, uint256 stablePrice) {
        IQuintessence.PoolInfo memory info = quintessence.getPool(poolId);
        IAthanorFull vault = IAthanorFull(info.vault);
        IPythia oracle = IPythia(vault.oracle());
        volatilePrice = oracle.getPrice(vault.asset());
        stablePrice = oracle.getPrice(vault.stableAsset());
    }

    // ═══════════════════════════════════════════════════════════
    //                   INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════════
    // Direct storage reads via staticcall for public state vars
    // that aren't on the interface but exist as public on Arcanum.

    function _totalSupplied(address cdp) internal view returns (uint256) {
        (bool ok, bytes memory data) = cdp.staticcall(abi.encodeWithSignature("totalSupplied()"));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    function _totalBorrowed(address cdp) internal view returns (uint256) {
        (bool ok, bytes memory data) = cdp.staticcall(abi.encodeWithSignature("totalBorrowed()"));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    function _liquidationCR(address cdp) internal view returns (uint256) {
        (bool ok, bytes memory data) = cdp.staticcall(abi.encodeWithSignature("liquidationCR()"));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    function _liquidationBonus(address cdp) internal view returns (uint256) {
        (bool ok, bytes memory data) = cdp.staticcall(abi.encodeWithSignature("liquidationBonus()"));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    function _suppliedAmount(address cdp, address user) internal view returns (uint256) {
        (bool ok, bytes memory data) = cdp.staticcall(abi.encodeWithSelector(bytes4(keccak256("suppliedAmount(address)")), user));
        return ok ? abi.decode(data, (uint256)) : 0;
    }

    /// @dev Read a position's liquidity from the pool and compute its token amounts.
    function _positionBreakdown(IUniswapV3Pool uniPool, address almAddr, int24 tickLower, int24 tickUpper, uint160 sqrtPriceX96)
        internal
        view
        returns (PositionBreakdown memory pb)
    {
        pb.tickLower = tickLower;
        pb.tickUpper = tickUpper;
        bytes32 key = PositionKey.compute(almAddr, tickLower, tickUpper);
        (pb.liquidity,,,,) = uniPool.positions(key);
        if (pb.liquidity > 0) {
            uint160 sqrtA = TickMath.getSqrtRatioAtTick(tickLower);
            uint160 sqrtB = TickMath.getSqrtRatioAtTick(tickUpper);
            if (sqrtPriceX96 <= sqrtA) {
                pb.amount0 = Math.mulDiv(uint256(pb.liquidity) << 96, sqrtB - sqrtA, uint256(sqrtB)) / sqrtA;
            } else if (sqrtPriceX96 < sqrtB) {
                pb.amount0 = Math.mulDiv(uint256(pb.liquidity) << 96, sqrtB - sqrtPriceX96, uint256(sqrtB)) / sqrtPriceX96;
                pb.amount1 = Math.mulDiv(pb.liquidity, sqrtPriceX96 - sqrtA, 1 << 96);
            } else {
                pb.amount1 = Math.mulDiv(pb.liquidity, sqrtB - sqrtA, 1 << 96);
            }
        }
    }

    /// @dev Query unclaimed fees from all 3 ALM positions in the Uniswap V3 pool.
    ///      Computes fees from feeGrowthInside accumulators (not just tokensOwed, which is stale between burns).
    function _getUnclaimedFees(IUniswapV3Pool uniPool, address almAddress, int24[2][3] memory positions)
        internal
        view
        returns (uint256 unclaimed0, uint256 unclaimed1)
    {
        (, int24 currentTick,,,,,) = uniPool.slot0();
        uint256 feeGrowthGlobal0 = uniPool.feeGrowthGlobal0X128();
        uint256 feeGrowthGlobal1 = uniPool.feeGrowthGlobal1X128();

        for (uint256 i; i < 3; i++) {
            int24 tickLower = positions[i][0];
            int24 tickUpper = positions[i][1];
            bytes32 key = PositionKey.compute(almAddress, tickLower, tickUpper);
            (uint128 liquidity, uint256 fgInside0Last, uint256 fgInside1Last, uint128 owed0, uint128 owed1) = uniPool.positions(key);

            unclaimed0 += owed0;
            unclaimed1 += owed1;

            if (liquidity > 0) {
                // Compute current feeGrowthInside from tick state
                (uint256 fgInside0, uint256 fgInside1) = _feeGrowthInside(uniPool, tickLower, tickUpper, currentTick, feeGrowthGlobal0, feeGrowthGlobal1);

                // unchecked subtraction handles uint256 overflow (Uniswap V3 design)
                unchecked {
                    unclaimed0 += uint256(liquidity) * (fgInside0 - fgInside0Last) >> 128;
                    unclaimed1 += uint256(liquidity) * (fgInside1 - fgInside1Last) >> 128;
                }
            }
        }
    }

    /// @dev Compute feeGrowthInside for a tick range from the pool's tick accumulators.
    function _feeGrowthInside(IUniswapV3Pool uniPool, int24 tickLower, int24 tickUpper, int24 currentTick, uint256 feeGrowthGlobal0, uint256 feeGrowthGlobal1)
        internal
        view
        returns (uint256 fgInside0, uint256 fgInside1)
    {
        (,, uint256 fgOutside0Lower, uint256 fgOutside1Lower,,,,) = uniPool.ticks(tickLower);
        (,, uint256 fgOutside0Upper, uint256 fgOutside1Upper,,,,) = uniPool.ticks(tickUpper);

        uint256 fgBelow0;
        uint256 fgBelow1;
        uint256 fgAbove0;
        uint256 fgAbove1;

        unchecked {
            if (currentTick >= tickLower) {
                fgBelow0 = fgOutside0Lower;
                fgBelow1 = fgOutside1Lower;
            } else {
                fgBelow0 = feeGrowthGlobal0 - fgOutside0Lower;
                fgBelow1 = feeGrowthGlobal1 - fgOutside1Lower;
            }

            if (currentTick < tickUpper) {
                fgAbove0 = fgOutside0Upper;
                fgAbove1 = fgOutside1Upper;
            } else {
                fgAbove0 = feeGrowthGlobal0 - fgOutside0Upper;
                fgAbove1 = feeGrowthGlobal1 - fgOutside1Upper;
            }

            fgInside0 = feeGrowthGlobal0 - fgBelow0 - fgAbove0;
            fgInside1 = feeGrowthGlobal1 - fgBelow1 - fgAbove1;
        }
    }
}
