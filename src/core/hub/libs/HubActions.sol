// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../../interfaces/IAzothCDP.sol";
import { IAzothHub } from "../../../interfaces/IAzothHub.sol";
import { TokenMath } from "../../../libraries/TokenMath.sol";
import { PriceFetcher } from "../../../libraries/PriceFetcher.sol";

library HubActions {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error PoolNotLive();
    error PositionExists();
    error ZeroAmount();
    error SlippageALM();
    error NoPosition();
    error InvalidAmount();
    error SlippageVolatile();
    error ZeroAmounts();
    error NoDebt();
    error DebtRatioWorsened();

    struct HubState {
        IAzothConfig config;
    }

    // ─── open ──────────────────────────────────────────────────────────

    function open(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        mapping(bytes32 => uint256) storage poolUserCount,
        bytes32 poolId,
        uint256 volatileAmount,
        uint256 minALM
    ) external {
        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        if (!pool.live) revert PoolNotLive();
        if (stakes[msg.sender][poolId].almHeld != 0) revert PositionExists();
        if (volatileAmount == 0) revert ZeroAmount();

        IERC20 volatile_ = IERC20(pool.volatile);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothALM alm = IAzothALM(pool.engine);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Pull volatile from user
        volatile_.safeTransferFrom(msg.sender, address(this), volatileAmount);

        // Compute equal-USD-value borrow in stable
        uint256 volPrice = PriceFetcher.readUSD(pool.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(pool.feedStable);
        uint256 borrowStable = TokenMath.fromUSD(TokenMath.toUSD(volatileAmount, volPrice, pool.decimalsVolatile), stabPrice, pool.decimalsStable);

        // Borrow stable from CDP -> stable flows to Hub
        cdp.openDebt(msg.sender, borrowStable);

        // Add liquidity to ALM with volatile + stable
        volatile_.forceApprove(address(alm), volatileAmount);
        stable_.forceApprove(address(alm), borrowStable);
        (uint256 almMinted,,) = alm.addLiquidity(volatileAmount, borrowStable, 0, 0, address(this));
        if (almMinted < minALM) revert SlippageALM();

        // Lock ALM tokens as collateral in CDP
        IERC20(address(alm)).forceApprove(address(cdp), almMinted);
        cdp.lockCollateral(msg.sender, almMinted);

        // Record stake
        stakes[msg.sender][poolId] =
            IAzothHub.Stake({ depositedVolatile: volatileAmount, almHeld: almMinted, stableDebt: borrowStable, openedAt: uint48(block.timestamp) });
        poolTotalDepositsVolatile[poolId] += volatileAmount;
        poolUserCount[poolId] += 1;

        emit IAzothHub.PositionOpened(msg.sender, poolId, volatileAmount, borrowStable, almMinted);
    }

    // ─── close ─────────────────────────────────────────────────────────

    function close(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        mapping(bytes32 => uint256) storage poolUserCount,
        bytes32 poolId,
        uint256 minVolatileOut
    ) external {
        IAzothHub.Stake memory stake = stakes[msg.sender][poolId];
        if (stake.almHeld == 0) revert NoPosition();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IERC20 volatile_ = IERC20(pool.volatile);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothALM alm = IAzothALM(pool.engine);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Unlock ALM from CDP -> ALM flows to Hub
        cdp.unlockCollateral(msg.sender, stake.almHeld);

        // Remove liquidity -> volatile + stable flow to Hub
        IERC20(address(alm)).forceApprove(address(alm), stake.almHeld);
        (uint256 gotA, uint256 gotB) = alm.removeLiquidity(stake.almHeld, 0, 0, address(this));

        // Repay debt — use all available stable, cap at actual debt
        uint256 debtToRepay = stake.stableDebt;
        uint256 stableForDebt = gotB < debtToRepay ? gotB : debtToRepay;

        // If LP proceeds don't cover the full debt, pull shortfall from user (Finding #3)
        uint256 debtRemaining = debtToRepay - stableForDebt;
        if (debtRemaining > 0) {
            stable_.safeTransferFrom(msg.sender, address(this), debtRemaining);
            stableForDebt = debtToRepay;
        }

        if (stableForDebt > 0) {
            stable_.forceApprove(address(cdp), stableForDebt);
            cdp.settleDebt(msg.sender, stableForDebt);
        }

        // Transfer remaining tokens to user
        uint256 remainingVolatile = gotA;
        uint256 remainingStable = gotB > debtToRepay ? gotB - debtToRepay : 0;

        if (remainingVolatile < minVolatileOut) revert SlippageVolatile();

        if (remainingVolatile > 0) volatile_.safeTransfer(msg.sender, remainingVolatile);
        if (remainingStable > 0) stable_.safeTransfer(msg.sender, remainingStable);

        // Clear stake
        uint256 deposited = stake.depositedVolatile;
        delete stakes[msg.sender][poolId];
        unchecked {
            poolTotalDepositsVolatile[poolId] -= deposited;
            poolUserCount[poolId] -= 1;
        }

        emit IAzothHub.PositionClosed(msg.sender, poolId, remainingVolatile, remainingStable, debtToRepay);
    }

    // ─── reduce ────────────────────────────────────────────────────────

    function reduce(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        bytes32 poolId,
        uint256 almToRemove,
        uint256 minVolatileOut
    ) external {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.almHeld == 0) revert NoPosition();
        if (almToRemove == 0 || almToRemove >= stake.almHeld) revert InvalidAmount();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IERC20 volatile_ = IERC20(pool.volatile);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothALM alm = IAzothALM(pool.engine);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Unlock the portion of ALM from CDP
        cdp.unlockCollateral(msg.sender, almToRemove);

        // Remove liquidity for the portion
        IERC20(address(alm)).forceApprove(address(alm), almToRemove);
        (uint256 gotA, uint256 gotB) = alm.removeLiquidity(almToRemove, 0, 0, address(this));

        // Proportional debt repayment
        uint256 origDebtPerAlm = stake.stableDebt * 1e18 / stake.almHeld;
        uint256 debtPortion = stake.stableDebt * almToRemove / stake.almHeld;
        if (debtPortion > 0 && gotB >= debtPortion) {
            stable_.forceApprove(address(cdp), debtPortion);
            cdp.settleDebt(msg.sender, debtPortion);
        } else if (debtPortion > 0) {
            // Repay what we can
            stable_.forceApprove(address(cdp), gotB);
            cdp.settleDebt(msg.sender, gotB);
            debtPortion = gotB;
        }

        // Transfer remaining tokens to user
        uint256 remainingStable = gotB - debtPortion;
        if (gotA < minVolatileOut) revert SlippageVolatile();

        if (gotA > 0) volatile_.safeTransfer(msg.sender, gotA);
        if (remainingStable > 0) stable_.safeTransfer(msg.sender, remainingStable);

        // Update stake proportionally
        uint256 volReduction = stake.depositedVolatile * almToRemove / stake.almHeld;
        stake.depositedVolatile -= volReduction;
        stake.stableDebt -= debtPortion;
        stake.almHeld -= almToRemove;
        poolTotalDepositsVolatile[poolId] -= volReduction;

        if (stake.almHeld > 0 && stake.stableDebt > 0) {
            if (stake.stableDebt * 1e18 / stake.almHeld > origDebtPerAlm) revert DebtRatioWorsened();
        }

        emit IAzothHub.PositionReduced(msg.sender, poolId, almToRemove, gotA, debtPortion, stake.almHeld, stake.stableDebt);
    }

    // ─── topUp ─────────────────────────────────────────────────────────

    function topUp(HubState storage s, mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes, bytes32 poolId, uint256 amountA, uint256 amountB)
        external
    {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.almHeld == 0) revert NoPosition();
        if (amountA == 0 && amountB == 0) revert ZeroAmounts();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IERC20 volatile_ = IERC20(pool.volatile);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Pull tokens from user
        if (amountA > 0) volatile_.safeTransferFrom(msg.sender, address(this), amountA);
        if (amountB > 0) stable_.safeTransferFrom(msg.sender, address(this), amountB);

        // Approve CDP and boost collateral (CDP adds liquidity internally)
        volatile_.forceApprove(address(cdp), amountA);
        stable_.forceApprove(address(cdp), amountB);
        uint256 almMinted = cdp.boostCollateral(msg.sender, amountA, amountB);

        stake.almHeld += almMinted;

        emit IAzothHub.CollateralBoosted(msg.sender, poolId, amountA, amountB, almMinted);
    }

    // ─── payDown ───────────────────────────────────────────────────────

    function payDown(HubState storage s, mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes, bytes32 poolId, uint256 stableAmount)
        external
    {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.stableDebt == 0) revert NoDebt();
        if (stableAmount == 0) revert ZeroAmount();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Cap at outstanding debt
        if (stableAmount > stake.stableDebt) stableAmount = stake.stableDebt;

        // Pull stable from user
        stable_.safeTransferFrom(msg.sender, address(this), stableAmount);

        // Settle debt with CDP
        stable_.forceApprove(address(cdp), stableAmount);
        cdp.settleDebt(msg.sender, stableAmount);

        stake.stableDebt -= stableAmount;

        emit IAzothHub.DebtReduced(msg.sender, poolId, stableAmount, stake.stableDebt);
    }

    // ─── liquidate ─────────────────────────────────────────────────────

    function liquidate(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        bytes32 poolId,
        address user,
        uint256 repayAmount
    ) external {
        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IERC20 stable_ = IERC20(pool.stable);
        IAzothCDP cdp = IAzothCDP(pool.lending);

        // Pull stable from liquidator — measure actual received for fee-on-transfer safety
        uint256 hubBalBefore = stable_.balanceOf(address(this));
        stable_.safeTransferFrom(msg.sender, address(this), repayAmount);
        uint256 received = stable_.balanceOf(address(this)) - hubBalBefore;

        // Approve CDP and seize using actual received amount
        stable_.forceApprove(address(cdp), received);
        uint256 almTaken = cdp.seize(user, received);

        // Compute actual repay consumed by CDP (may be capped internally)
        uint256 actualRepay = received - (stable_.balanceOf(address(this)) - hubBalBefore);

        // Refund unconsumed stable to liquidator
        uint256 unconsumed = stable_.balanceOf(address(this)) - hubBalBefore;
        if (unconsumed > 0) stable_.safeTransfer(msg.sender, unconsumed);

        // Sync Hub stake with CDP state post-liquidation (Finding #2)
        IAzothHub.Stake storage stake = stakes[user][poolId];
        stake.almHeld = almTaken > stake.almHeld ? 0 : stake.almHeld - almTaken;
        stake.stableDebt -= (stake.stableDebt > actualRepay ? actualRepay : stake.stableDebt);

        // Transfer seized ALM to liquidator
        IERC20(address(IAzothALM(pool.engine))).safeTransfer(msg.sender, almTaken);

        emit IAzothHub.LiquidationTriggered(user, poolId, msg.sender, actualRepay, almTaken);
    }
}
