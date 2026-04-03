// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAzothConfig } from "../interfaces/IAzothConfig.sol";
import { IAzothHub } from "../interfaces/IAzothHub.sol";
import { IAzothVault } from "../interfaces/IAzothVault.sol";
import { IEngineViewer } from "../interfaces/IEngineViewer.sol";
import { ILendingViewer } from "../interfaces/ILendingViewer.sol";
import { IHubViewer } from "../interfaces/IHubViewer.sol";
import { IAzothLens } from "../interfaces/IAzothLens.sol";
import { PriceFetcher } from "../libraries/PriceFetcher.sol";
import { TokenMath } from "../libraries/TokenMath.sol";
import { IAzothALM } from "../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../interfaces/IAzothCDP.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { LendingAccounting } from "../core/lending/libs/LendingAccounting.sol";

/// @title AzothLens — Aggregated frontend data layer (not proxied)
contract AzothLens is IAzothLens {
    IAzothConfig public immutable config;
    IHubViewer public immutable hubViewer;

    constructor(address _config, address _hubViewer) {
        config = IAzothConfig(_config);
        hubViewer = IHubViewer(_hubViewer);
    }

    // ─── Protocol Dashboard ──────────────────────────────────
    function protocolSnapshot() external view override returns (ProtocolSnapshot memory snap) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        snap.activePools = len;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = config.getPool(pools[i]);
            IEngineViewer ev = IEngineViewer(p.engineViewer);
            IAzothCDP cdp = IAzothCDP(p.lending);
            snap.totalValueLockedUSD += ev.totalValueUSD();
            snap.totalStableSupplied += cdp.poolDeposits();
            snap.totalStableBorrowed += cdp.poolBorrowed();
            snap.totalStableAvailable += cdp.poolAvailable();
            snap.totalFeesEarnedUSD += cdp.earnedFeesStable();
            snap.activePositions += hubViewer.poolActiveUsers(pools[i]);
            unchecked {
                ++i;
            }
        }
    }

    // ─── Pool Cards ──────────────────────────────────────────
    function poolCard(bytes32 poolId) public view override returns (PoolCard memory card) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        IAzothCDP cdp = IAzothCDP(p.lending);

        card.poolId = poolId;
        card.volatile = p.volatile;
        card.stable = p.stable;
        card.volatileSymbol = IERC20Metadata(p.volatile).symbol();
        card.stableSymbol = IERC20Metadata(p.stable).symbol();
        card.decimalsVolatile = p.decimalsVolatile;
        card.decimalsStable = p.decimalsStable;
        card.feeTier = uint24(IUniswapV3Pool(p.uniPool).fee());
        card.engineTVL_USD = ev.totalValueUSD();
        card.almSupply = ev.totalMinted();
        card.almPriceUSD = ev.tokenPriceUSD();
        card.currentTick = ev.currentTick();
        (card.wideRange[0], card.wideRange[1], card.baseRange[0], card.baseRange[1], card.limitRange[0], card.limitRange[1]) = ev.activeRanges();
        (card.wideLiquidity, card.baseLiquidity, card.limitLiquidity) = ev.rangeLiquidities();
        uint256 deposits = cdp.poolDeposits();
        card.cdpTotalSupplied = deposits;
        card.cdpAvailable = cdp.poolAvailable();
        card.cdpUtilBps = deposits > 0 ? cdp.poolBorrowed() * 10000 / deposits : 0;
        uint256 supply = IERC20(address(cdp)).totalSupply();
        uint256 stableUnit = 10 ** p.decimalsStable;
        card.cdpSharePrice = supply > 0 ? cdp.totalAssets() * stableUnit / supply : stableUnit;
        card.cdpFeesEarned = cdp.earnedFeesStable();
        card.totalDepositsVolatile = hubViewer.poolVolatileDeposited(poolId);
        card.activeUsers = hubViewer.poolActiveUsers(poolId);
        card.live = p.live;

        // Vault data
        if (p.vault != address(0)) {
            IAzothVault vault = IAzothVault(p.vault);
            card.vaultSharePrice = vault.sharePrice();
            card.vaultTotalShares = IERC20(p.vault).totalSupply();
            card.vaultTotalCollateralALM = vault.totalCollateralALM();
            card.vaultTotalDebtStable = vault.totalDebtStable();
            card.vaultHealthFactor = vault.healthFactor();
        }

        // APY estimation from pending fees
        (card.estimatedLpApyBps, card.estimatedSupplyApyBps) =
            _estimateApys(ev, p.feedVolatile, p.feedStable, p.decimalsVolatile, p.decimalsStable, card.engineTVL_USD, card.cdpTotalSupplied);
    }

    function _pendingFeesUSD(IEngineViewer ev, address feedVol, address feedStab, uint8 decVol, uint8 decStab) internal view returns (uint256 result) {
        uint256 fA;
        uint256 fB;
        {
            (uint128 pA, uint128 pB) = ev.grossPendingFees();
            (uint128 cA, uint128 cB) = ev.cdpOwedFees();
            (uint128 tA, uint128 tB) = ev.treasuryOwedFees();
            fA = uint256(pA) + uint256(cA) + uint256(tA);
            fB = uint256(pB) + uint256(cB) + uint256(tB);
        }
        result = TokenMath.toUSD(fA, PriceFetcher.readUSD(feedVol), decVol) + TokenMath.toUSD(fB, PriceFetcher.readUSD(feedStab), decStab);
    }

    function _estimateApys(IEngineViewer ev, address feedVol, address feedStab, uint8 decVol, uint8 decStab, uint256 tvlUSD, uint256 cdpSupplied)
        internal
        view
        returns (uint256 lpApy, uint256 supplyApy)
    {
        uint256 feesUSD = _pendingFeesUSD(ev, feedVol, feedStab, decVol, decStab);
        if (tvlUSD == 0 || feesUSD == 0) return (0, 0);

        uint48 lr = ev.lastRebalanceTimestamp();
        uint256 elapsed = lr > 0 ? block.timestamp - uint256(lr) : 1 hours;
        if (elapsed == 0) elapsed = 1;

        uint256 annual = feesUSD * 365 days / elapsed;
        uint256 cdpBps = uint256(config.cdpFeeShareBps());
        lpApy = annual * (10000 - cdpBps - uint256(config.protocolFeeShareBps())) / tvlUSD;

        if (cdpSupplied > 0) {
            uint256 sp = PriceFetcher.readUSD(feedStab);
            uint256 cdpUSD = TokenMath.toUSD(cdpSupplied, sp, decStab);
            if (cdpUSD > 0) supplyApy = annual * cdpBps / cdpUSD;
        }
    }

    function allPoolCards() external view override returns (PoolCard[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        PoolCard[] memory cards = new PoolCard[](len);
        for (uint256 i; i < len;) {
            cards[i] = poolCard(pools[i]);
            unchecked {
                ++i;
            }
        }
        return cards;
    }

    // ─── User Portfolio ──────────────────────────────────────
    function userPortfolio(address user) external view override returns (PortfolioEntry[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            if (hubViewer.hasPosition(user, pools[i])) count++;
            unchecked {
                ++i;
            }
        }
        PortfolioEntry[] memory entries = new PortfolioEntry[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            if (hubViewer.hasPosition(user, pools[i])) {
                entries[idx] = this.userPortfolioEntry(user, pools[i]);
                idx++;
            }
            unchecked {
                ++i;
            }
        }
        return entries;
    }

    function userPortfolioEntry(address user, bytes32 poolId) external view override returns (PortfolioEntry memory entry) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        entry.poolId = poolId;
        entry.pairLabel = string.concat(IERC20Metadata(p.volatile).symbol(), "/", IERC20Metadata(p.stable).symbol());
        entry.depositedVolatile = sv.depositedVolatile;
        entry.vaultShares = sv.vaultShares;
        entry.almValueUSD = sv.almValueUSD;
        entry.debtValueUSD = sv.debtValueUSD;
        entry.currentEquityUSD = sv.equityUSD;
        entry.currentEquityVolatile = sv.equityInVolatile;
        entry.collateralRatioBps = sv.collateralRatioBps;
        entry.healthFactor = sv.healthFactor;
        entry.liquidatable = sv.liquidatable;
        entry.liquidationPriceUSD = sv.liquidationPrice;
        entry.pnlUSD = sv.pnlUSD;
        if (sv.depositedVolatile > 0) {
            uint256 depValueUSD = TokenMath.toUSD(sv.depositedVolatile, sv.currentVolatilePrice, p.decimalsVolatile);
            entry.pnlPercent = depValueUSD > 0 ? sv.pnlUSD * 10000 / int256(depValueUSD) : int256(0);
        }
    }

    // ─── Supplier View ───────────────────────────────────────
    function supplierPositions(address user) external view override returns (SupplierView[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = config.getPool(pools[i]);
            if (IERC20(p.lending).balanceOf(user) > 0) count++;
            unchecked {
                ++i;
            }
        }
        SupplierView[] memory views = new SupplierView[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = config.getPool(pools[i]);
            address lending = p.lending;
            uint256 shares = IERC20(lending).balanceOf(user);
            if (shares > 0) {
                IAzothCDP cdp = IAzothCDP(lending);
                uint256 cdpSupply = IERC20(lending).totalSupply();
                uint256 redeemable = cdpSupply > 0 ? shares * cdp.totalAssets() / cdpSupply : 0;
                uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
                views[idx] = SupplierView({
                    poolId: pools[i],
                    pairLabel: string.concat(IERC20Metadata(p.volatile).symbol(), "/", IERC20Metadata(p.stable).symbol()),
                    sharesHeld: shares,
                    shareValueUSD: TokenMath.toUSD(redeemable, stabPrice, p.decimalsStable),
                    redeemableUSDC: redeemable,
                    apyBps: 0
                });
                idx++;
            }
            unchecked {
                ++i;
            }
        }
        return views;
    }

    // ─── Estimators ──────────────────────────────────────────
    function estimateOpen(bytes32 poolId, uint256 volatileAmount)
        external
        view
        override
        returns (uint256 borrow, uint256 estALM, uint256 crBps, uint256 liqPrice)
    {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        borrow = TokenMath.fromUSD(TokenMath.toUSD(volatileAmount, volPrice, p.decimalsVolatile), stabPrice, p.decimalsStable);
        estALM = vault.previewDeposit(volatileAmount);
        crBps = 20000;
        liqPrice = volPrice * uint256(config.liquidationThresholdBps()) / 20000;
    }

    function estimateClose(address user, bytes32 poolId) external view override returns (uint256 estVolatile, uint256 debtRepay, int256 estPnl) {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        if (sv.vaultShares == 0) return (0, 0, 0);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);

        estVolatile = vault.previewWithdraw(sv.vaultShares);

        // Per-user debt from vault
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        debtRepay = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;

        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 valueBack = TokenMath.toUSD(estVolatile, volPrice, p.decimalsVolatile);
        uint256 depValue = TokenMath.toUSD(sv.depositedVolatile, volPrice, p.decimalsVolatile);
        estPnl = int256(valueBack) - int256(depValue);
    }

    function estimateTopUp(address user, bytes32 poolId, uint256 amtA, uint256 amtB)
        external
        view
        override
        returns (uint256 estALM, uint256 newCR, uint256 newLiqPrice)
    {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        (estALM,,) = ev.previewDeposit(amtA, amtB);
        uint256 newAlm = sv.vaultShares + estALM;
        uint256 almPriceUSD = ev.tokenPriceUSD();
        uint256 almValueUSD = newAlm * almPriceUSD / 1e18;
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        IAzothVault vault = IAzothVault(p.vault);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 debt = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        uint256 debtUSD = TokenMath.toUSD(debt, stabPrice, p.decimalsStable);
        newCR = debtUSD > 0 ? almValueUSD * 10000 / debtUSD : type(uint256).max;
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        newLiqPrice = volPrice * uint256(config.liquidationThresholdBps()) * debtUSD / (almValueUSD * 10000);
    }

    function estimatePayDown(address user, bytes32 poolId, uint256 stable)
        external
        view
        override
        returns (uint256 newDebt, uint256 newCR, uint256 newLiqPrice)
    {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 currentDebt = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        newDebt = currentDebt > stable ? currentDebt - stable : 0;
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        uint256 almPriceUSD = ev.tokenPriceUSD();
        uint256 almValueUSD = sv.vaultShares * almPriceUSD / 1e18;
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 debtUSD = TokenMath.toUSD(newDebt, stabPrice, p.decimalsStable);
        newCR = debtUSD > 0 ? almValueUSD * 10000 / debtUSD : type(uint256).max;
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        newLiqPrice = debtUSD > 0 && almValueUSD > 0 ? volPrice * uint256(config.liquidationThresholdBps()) * debtUSD / (almValueUSD * 10000) : 0;
    }

    // ─── Oracle Data ─────────────────────────────────────────
    function volatilePrice(bytes32 poolId) external view override returns (uint256) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        return PriceFetcher.readUSD(p.feedVolatile);
    }

    function stablePrice(bytes32 poolId) external view override returns (uint256) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        return PriceFetcher.readUSD(p.feedStable);
    }

    function spotTick(bytes32 poolId) external view override returns (int24) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        (, int24 tick,,,,,) = IUniswapV3Pool(p.uniPool).slot0();
        return tick;
    }

    function twapTick(bytes32 poolId) external view override returns (int24) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        uint32 window = config.twapWindowSeconds();
        if (window == 0) return int24(0);
        return PriceFetcher.twapTick(IUniswapV3Pool(p.uniPool), window);
    }

    // ─── Liquidation Scanner ─────────────────────────────────
    function scanLiquidatable(address[] calldata users) external view override returns (LiquidatablePosition[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 usersLen = users.length;
        uint256 poolsLen = pools.length;

        // With vault architecture, liquidation is at vault level, not per-user.
        // We still scan users to find those with positions in unhealthy vaults.
        uint256 count;
        for (uint256 i; i < usersLen;) {
            for (uint256 j; j < poolsLen;) {
                if (hubViewer.hasPosition(users[i], pools[j])) {
                    IHubViewer.StakeView memory sv = hubViewer.stakeDetails(users[i], pools[j]);
                    if (sv.liquidatable) count++;
                }
                unchecked {
                    ++j;
                }
            }
            unchecked {
                ++i;
            }
        }
        LiquidatablePosition[] memory results = new LiquidatablePosition[](count);
        uint256 idx;
        for (uint256 i; i < usersLen;) {
            for (uint256 j; j < poolsLen;) {
                if (hubViewer.hasPosition(users[i], pools[j])) {
                    IHubViewer.StakeView memory sv = hubViewer.stakeDetails(users[i], pools[j]);
                    if (sv.liquidatable) {
                        results[idx++] = _buildLiqPos(users[i], pools[j], sv);
                    }
                }
                unchecked {
                    ++j;
                }
            }
            unchecked {
                ++i;
            }
        }
        return results;
    }

    function _buildLiqPos(address user, bytes32 poolId, IHubViewer.StakeView memory sv) internal view returns (LiquidatablePosition memory) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 userShares = sv.vaultShares;
        uint256 debt = totalSupply > 0 ? vault.totalDebtStable() * userShares / totalSupply : 0;
        uint16 maxCloseBps = config.maxLiquidationCloseBps();
        uint16 bonusBps = config.liquidationBonusBps();
        return LiquidatablePosition({
            user: user,
            poolId: poolId,
            debt: debt,
            collateralValueUSD: sv.almValueUSD,
            healthFactor: sv.healthFactor,
            maxRepay: debt * uint256(maxCloseBps) / 10000,
            estimatedBonus: debt * uint256(maxCloseBps) * uint256(bonusBps) / (10000 * 10000)
        });
    }
}
