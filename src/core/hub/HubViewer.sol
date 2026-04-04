// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothHub } from "../../interfaces/IAzothHub.sol";
import { IHubViewer } from "../../interfaces/IHubViewer.sol";
import { IAzothVault } from "../../interfaces/IAzothVault.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";
import { IEngineViewer } from "../../interfaces/IEngineViewer.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @title HubViewer — All user position read functions (not proxied)
contract HubViewer is IHubViewer {
    IAzothHub public immutable hub;
    IAzothConfig public immutable config;

    /// @notice Deploys the viewer with references to the hub and config contracts
    constructor(address _hub, address _config) {
        hub = IAzothHub(_hub);
        config = IAzothConfig(_config);
    }

    /// @notice Returns enriched stake views for all pools where the user has an active position
    function allStakes(address user) external view override returns (StakeView[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            (uint256 dep,,) = hub.stakes(user, pools[i]);
            if (dep > 0) count++;
            unchecked {
                ++i;
            }
        }

        StakeView[] memory result = new StakeView[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            (uint256 dep,,) = hub.stakes(user, pools[i]);
            if (dep > 0) {
                result[idx] = _buildStakeView(user, pools[i]);
                idx++;
            }
            unchecked {
                ++i;
            }
        }
        return result;
    }

    /// @notice Returns a detailed stake view for a specific user and pool
    function stakeDetails(address user, bytes32 poolId) external view override returns (StakeView memory) {
        return _buildStakeView(user, poolId);
    }

    /// @notice Checks whether a user has an active position in a given pool
    function hasPosition(address user, bytes32 poolId) external view override returns (bool) {
        (uint256 dep,,) = hub.stakes(user, poolId);
        return dep > 0;
    }

    /// @notice Simulates opening a position and returns estimated borrow, shares, CR, and liquidation price
    function previewOpen(bytes32 poolId, uint256 volatileAmount) external view override returns (OpenPreview memory) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);

        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);

        // Estimate shares minted via vault preview
        uint256 estShares = vault.previewDeposit(volatileAmount);

        // Initial CR = 200% (2x leverage)
        uint256 crBps = 20000;

        // Estimate borrow: 1:1 value match of volatile deposited
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 borrowStable = TokenMath.fromUSD(TokenMath.toUSD(volatileAmount, volPrice, p.decimalsVolatile), stabPrice, p.decimalsStable);

        // Liquidation price: price at which health factor = 1
        uint24 liqThresholdBps = config.liquidationThresholdBps();
        uint256 liqPrice = volPrice * uint256(liqThresholdBps) / 20000;

        return OpenPreview(borrowStable, estShares, crBps, liqPrice);
    }

    /// @notice Simulates closing a position and returns estimated volatile back, debt, and PnL
    function previewClose(address user, bytes32 poolId) external view override returns (ClosePreview memory) {
        (uint256 dep, uint256 shares,) = hub.stakes(user, poolId);
        if (shares == 0) return ClosePreview(0, 0, 0, 0, 0, 0);

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IAzothVault vault = IAzothVault(p.vault);

        // Estimate volatile back from vault
        uint256 estVolatileBack = vault.previewWithdraw(shares);

        // Per-user debt from vault
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 debt = totalSupply > 0 ? vault.totalDebtStable() * shares / totalSupply : 0;

        // PnL vs holding
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 currentValueUSD = TokenMath.toUSD(estVolatileBack, volPrice, p.decimalsVolatile);
        uint256 holdValueUSD = TokenMath.toUSD(dep, volPrice, p.decimalsVolatile);
        int256 pnl = int256(currentValueUSD) - int256(holdValueUSD);

        return ClosePreview(shares, estVolatileBack, 0, debt, estVolatileBack, pnl);
    }

    /// @notice Returns the total volatile tokens deposited across all users in a pool
    function poolVolatileDeposited(bytes32 poolId) external view override returns (uint256) {
        return hub.poolTotalDepositsVolatile(poolId);
    }

    /// @notice Returns the number of active users with positions in a pool
    function poolActiveUsers(bytes32 poolId) external view override returns (uint256) {
        return hub.poolUserCount(poolId);
    }

    /// @notice Builds a full StakeView with prices, equity, health factor, and PnL for a user position
    function _buildStakeView(address user, bytes32 poolId) internal view returns (StakeView memory v) {
        (uint256 dep, uint256 shares, uint48 opened) = hub.stakes(user, poolId);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        v.poolId = poolId;
        v.volatile = p.volatile;
        v.stable = p.stable;
        v.volatileSymbol = IERC20Metadata(p.volatile).symbol();
        v.stableSymbol = IERC20Metadata(p.stable).symbol();
        v.depositedVolatile = dep;
        v.vaultShares = shares;
        v.openedAt = opened;

        if (shares == 0) return v;

        IAzothVault vault = IAzothVault(p.vault);
        uint256 totalSupply = IERC20(p.vault).totalSupply();

        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        v.currentVolatilePrice = volPrice;

        // Per-user ALM value from vault
        uint256 userALM = totalSupply > 0 ? vault.totalCollateralALM() * shares / totalSupply : 0;
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        uint256 almPriceUSD = ev.tokenPriceUSD();
        v.almValueUSD = userALM * almPriceUSD / 1e18;

        // Per-user debt from vault
        uint256 userDebt = totalSupply > 0 ? vault.totalDebtStable() * shares / totalSupply : 0;
        v.debtValueUSD = TokenMath.toUSD(userDebt, stabPrice, p.decimalsStable);

        // Equity
        v.equityUSD = v.almValueUSD > v.debtValueUSD ? v.almValueUSD - v.debtValueUSD : 0;
        v.equityInVolatile = volPrice > 0 ? v.equityUSD * 1e18 / volPrice : 0;
        v.equityInVolatile = TokenMath.denormalize(v.equityInVolatile, p.decimalsVolatile);

        // CR and health factor — use vault-level health factor
        if (v.debtValueUSD > 0) {
            v.collateralRatioBps = v.almValueUSD * 10000 / v.debtValueUSD;
            v.healthFactor = vault.healthFactor();
            v.liquidatable = v.healthFactor < 1e18;
            uint24 liqThresholdBps = config.liquidationThresholdBps();
            v.liquidationPrice = volPrice * uint256(liqThresholdBps) / 20000;
        } else {
            v.collateralRatioBps = type(uint256).max;
            v.healthFactor = type(uint256).max;
        }

        // PnL
        uint256 holdValueUSD = TokenMath.toUSD(dep, volPrice, p.decimalsVolatile);
        v.pnlUSD = int256(v.equityUSD) - int256(holdValueUSD);
    }
}
