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
import { AzothLensLib } from "./libs/AzothLensLib.sol";

/// @title AzothLens — Single view point for every protocol contract
/// @notice Individual getters are available via the snapshot structs.
///         For granular reads, call the underlying contracts directly.
contract AzothLens is IAzothLens {
    IAzothConfig public immutable config;
    IHubViewer public immutable hubViewer;

    constructor(address _config, address _hubViewer) {
        config = IAzothConfig(_config);
        hubViewer = IHubViewer(_hubViewer);
    }

    // ─── Internal Helpers ───────────────────────────────────────

    function _pool(bytes32 poolId) private view returns (IAzothConfig.PoolEntry memory) {
        return config.getPool(poolId);
    }

    function _ev(IAzothConfig.PoolEntry memory p) private pure returns (IEngineViewer) {
        return IEngineViewer(p.engineViewer);
    }

    function _lv(IAzothConfig.PoolEntry memory p) private pure returns (ILendingViewer) {
        return ILendingViewer(p.lendingViewer);
    }

    function _cdp(IAzothConfig.PoolEntry memory p) private pure returns (IAzothCDP) {
        return IAzothCDP(p.lending);
    }

    function _vault(IAzothConfig.PoolEntry memory p) private pure returns (IAzothVault) {
        return IAzothVault(p.vault);
    }

    // ═══════════════════════════════════════════════════════════════
    //  SNAPSHOTS — All state in one call per subsystem
    // ═══════════════════════════════════════════════════════════════

    /// @notice Protocol-wide aggregate stats across all pools
    function protocolSnapshot() external view override returns (ProtocolSnapshot memory snap) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        snap.activePools = len;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = _pool(pools[i]);
            snap.totalValueLockedUSD += _ev(p).totalValueUSD();
            snap.totalStableSupplied += _cdp(p).poolDeposits();
            snap.totalStableBorrowed += _cdp(p).poolBorrowed();
            snap.totalStableAvailable += _cdp(p).poolAvailable();
            snap.totalFeesEarnedUSD += _cdp(p).earnedFeesStable();
            snap.activePositions += hubViewer.poolActiveUsers(pools[i]);
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Global config parameters
    function globalConfig() external view returns (AzothLensLib.ConfigSnapshot memory) {
        return AzothLensLib.configSnapshot(config);
    }

    /// @notice Full ALM engine state for a pool
    function almSnapshot(bytes32 poolId) external view returns (AzothLensLib.ALMSnapshot memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.almSnapshot(_ev(p), IAzothALM(p.engine));
    }

    /// @notice Full CDP lending state for a pool
    function cdpSnapshot(bytes32 poolId) external view returns (AzothLensLib.CDPSnapshot memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.cdpSnapshot(_lv(p), _cdp(p));
    }

    /// @notice Full vault state for a pool
    function vaultSnapshot(bytes32 poolId) external view returns (AzothLensLib.VaultSnapshot memory) {
        return AzothLensLib.vaultSnapshot(_vault(_pool(poolId)));
    }

    /// @notice All 3 share balances + USD values for a user in one call
    function userBalances(address user, bytes32 poolId) external view returns (AzothLensLib.UserBalances memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.userBalances(user, IAzothALM(p.engine), _cdp(p), _vault(p), _ev(p), _lv(p), p);
    }

    /// @notice Extended debt position view with liquidation info
    function cdpDebtView(bytes32 poolId, address user) external view returns (AzothLensLib.DebtView memory) {
        return AzothLensLib.debtView(user, _lv(_pool(poolId)));
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL CARDS
    // ═══════════════════════════════════════════════════════════════

    /// @notice Rich pool summary for frontend display
    function poolCard(bytes32 poolId) public view override returns (PoolCard memory card) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IEngineViewer ev = _ev(p);
        IAzothCDP cdp = _cdp(p);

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

        if (p.vault != address(0)) {
            IAzothVault vault = _vault(p);
            card.vaultSharePrice = vault.sharePrice();
            card.vaultTotalShares = IERC20(p.vault).totalSupply();
            card.vaultTotalCollateralALM = vault.totalCollateralALM();
            card.vaultTotalDebtStable = vault.totalDebtStable();
            card.vaultHealthFactor = vault.healthFactor();
        }
    }

    /// @notice Pool cards for all registered pools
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

    // ═══════════════════════════════════════════════════════════════
    //  USER PORTFOLIO
    // ═══════════════════════════════════════════════════════════════

    /// @notice All open positions for a user across all pools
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

    /// @notice Single position details for a user in a pool
    function userPortfolioEntry(address user, bytes32 poolId) external view override returns (PortfolioEntry memory entry) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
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

    /// @notice CDP supplier positions across all pools
    function supplierPositions(address user) external view override returns (SupplierView[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            if (IERC20(config.getPool(pools[i]).lending).balanceOf(user) > 0) count++;
            unchecked {
                ++i;
            }
        }
        SupplierView[] memory views = new SupplierView[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = _pool(pools[i]);
            uint256 shares = IERC20(p.lending).balanceOf(user);
            if (shares > 0) {
                IAzothCDP cdp = _cdp(p);
                uint256 cdpSupply = IERC20(p.lending).totalSupply();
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

    // ═══════════════════════════════════════════════════════���═══════
    //  HUB VIEWS
    // ═══════════════════════════════════════════════════════════════

    /// @notice Enriched stake details for a user
    function hubStakeDetails(address user, bytes32 poolId) external view returns (IHubViewer.StakeView memory) {
        return hubViewer.stakeDetails(user, poolId);
    }

    /// @notice All stakes for a user across all pools
    function hubAllStakes(address user) external view returns (IHubViewer.StakeView[] memory) {
        return hubViewer.allStakes(user);
    }

    /// @notice Preview open position outcome
    function hubPreviewOpen(bytes32 poolId, uint256 volatileAmount) external view returns (IHubViewer.OpenPreview memory) {
        return hubViewer.previewOpen(poolId, volatileAmount);
    }

    /// @notice Preview close position outcome
    function hubPreviewClose(address user, bytes32 poolId) external view returns (IHubViewer.ClosePreview memory) {
        return hubViewer.previewClose(user, poolId);
    }

    // ═════════════════════════════════════════════════════════════���═
    //  ORACLE / PRICE
    // ═══════════════════════════════════════════════════════════════

    /// @notice Volatile token Chainlink price in USD (WAD)
    function volatilePrice(bytes32 poolId) external view override returns (uint256) {
        return PriceFetcher.readUSD(_pool(poolId).feedVolatile);
    }

    /// @notice Stable token Chainlink price in USD (WAD)
    function stablePrice(bytes32 poolId) external view override returns (uint256) {
        return PriceFetcher.readUSD(_pool(poolId).feedStable);
    }

    /// @notice Current Uniswap V3 spot tick
    function spotTick(bytes32 poolId) external view override returns (int24) {
        (, int24 tick,,,,,) = IUniswapV3Pool(_pool(poolId).uniPool).slot0();
        return tick;
    }

    /// @notice TWAP tick over the configured window
    function twapTick(bytes32 poolId) external view override returns (int24) {
        uint32 window = config.twapWindowSeconds();
        if (window == 0) return int24(0);
        return PriceFetcher.twapTick(IUniswapV3Pool(_pool(poolId).uniPool), window);
    }
}
