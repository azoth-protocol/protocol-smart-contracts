// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothHub } from "../../interfaces/IAzothHub.sol";
import { IHubViewer } from "../../interfaces/IHubViewer.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../libraries/TokenMath.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../interfaces/IAzothCDP.sol";
import { IEngineViewer } from "../../interfaces/IEngineViewer.sol";
import { LendingAccounting } from "../lending/libs/LendingAccounting.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @title HubViewer — All user position read functions (not proxied)
contract HubViewer is IHubViewer {
    IAzothHub public immutable hub;
    IAzothConfig public immutable config;

    constructor(address _hub, address _config) {
        hub = IAzothHub(_hub);
        config = IAzothConfig(_config);
    }

    function allStakes(address user) external view override returns (StakeView[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            (uint256 dep,,,) = hub.stakes(user, pools[i]);
            if (dep > 0) count++;
            unchecked {
                ++i;
            }
        }

        StakeView[] memory result = new StakeView[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            (uint256 dep,,,) = hub.stakes(user, pools[i]);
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

    function stakeDetails(address user, bytes32 poolId) external view override returns (StakeView memory) {
        return _buildStakeView(user, poolId);
    }

    function hasPosition(address user, bytes32 poolId) external view override returns (bool) {
        (uint256 dep,,,) = hub.stakes(user, poolId);
        return dep > 0;
    }

    function previewOpen(bytes32 poolId, uint256 volatileAmount) external view override returns (OpenPreview memory) {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        uint256 borrowStable = TokenMath.fromUSD(TokenMath.toUSD(volatileAmount, volPrice, p.decimalsVolatile), stabPrice, p.decimalsStable);

        // Estimate ALM minted: use engine viewer's previewDeposit
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        (uint256 estALM,,) = ev.previewDeposit(volatileAmount, borrowStable);

        // Initial CR = 200% (2x leverage)
        uint256 crBps = 20000;

        // Liquidation price: price at which health factor = 1
        uint24 liqThresholdBps = config.liquidationThresholdBps();
        uint256 liqPrice = volPrice * uint256(liqThresholdBps) / 20000;

        return OpenPreview(borrowStable, estALM, crBps, liqPrice);
    }

    function previewClose(address user, bytes32 poolId) external view override returns (ClosePreview memory) {
        (uint256 dep, uint256 alm, uint256 debt,) = hub.stakes(user, poolId);
        if (alm == 0) return ClosePreview(0, 0, 0, 0, 0, 0);

        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        IEngineViewer ev = IEngineViewer(p.engineViewer);

        (uint256 estA, uint256 estB) = ev.previewWithdraw(alm);
        uint256 netVolatile = estA;
        uint256 netStable = estB > debt ? estB - debt : 0;

        // PnL vs holding: compare current value to deposited value
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 currentValueUSD = TokenMath.toUSD(netVolatile, volPrice, p.decimalsVolatile) + TokenMath.toUSD(netStable, stabPrice, p.decimalsStable);
        uint256 holdValueUSD = TokenMath.toUSD(dep, volPrice, p.decimalsVolatile);
        int256 pnl = int256(currentValueUSD) - int256(holdValueUSD);

        return ClosePreview(alm, estA, estB, debt, netVolatile, pnl);
    }

    function poolVolatileDeposited(bytes32 poolId) external view override returns (uint256) {
        return hub.poolTotalDepositsVolatile(poolId);
    }

    function poolActiveUsers(bytes32 poolId) external view override returns (uint256) {
        return hub.poolUserCount(poolId);
    }

    function _buildStakeView(address user, bytes32 poolId) internal view returns (StakeView memory v) {
        (uint256 dep, uint256 alm, uint256 debt, uint48 opened) = hub.stakes(user, poolId);
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        v.poolId = poolId;
        v.volatile = p.volatile;
        v.stable = p.stable;
        v.volatileSymbol = IERC20Metadata(p.volatile).symbol();
        v.stableSymbol = IERC20Metadata(p.stable).symbol();
        v.depositedVolatile = dep;
        v.almHeld = alm;
        v.stableDebt = debt;
        v.openedAt = opened;

        if (alm == 0) return v;

        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        v.currentVolatilePrice = volPrice;

        // ALM value
        IEngineViewer ev = IEngineViewer(p.engineViewer);
        uint256 almPriceUSD = ev.tokenPriceUSD();
        v.almValueUSD = alm * almPriceUSD / 1e18;

        // Debt value
        v.debtValueUSD = TokenMath.toUSD(debt, stabPrice, p.decimalsStable);

        // Equity
        v.equityUSD = v.almValueUSD > v.debtValueUSD ? v.almValueUSD - v.debtValueUSD : 0;
        v.equityInVolatile = volPrice > 0 ? v.equityUSD * 1e18 / volPrice : 0;
        v.equityInVolatile = TokenMath.denormalize(v.equityInVolatile, p.decimalsVolatile);

        // CR and health factor
        if (v.debtValueUSD > 0) {
            v.collateralRatioBps = v.almValueUSD * 10000 / v.debtValueUSD;
            uint24 liqThresholdBps = config.liquidationThresholdBps();
            v.healthFactor = v.almValueUSD * 1e18 * 10000 / (v.debtValueUSD * uint256(liqThresholdBps));
            v.liquidatable = v.healthFactor < 1e18;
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
