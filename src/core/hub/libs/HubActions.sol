// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";
import { IAzothVault } from "../../../interfaces/IAzothVault.sol";
import { IAzothCDP } from "../../../interfaces/IAzothCDP.sol";
import { IAzothHub } from "../../../interfaces/IAzothHub.sol";

library HubActions {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error PoolNotLive();
    error PositionExists();
    error ZeroAmount();
    error SlippageShares();
    error NoPosition();
    error InvalidAmount();
    error SlippageVolatile();
    error ZeroAmounts();
    error NoDebt();

    struct HubState {
        IAzothConfig config;
    }

    // ─── open ──────────────────────────────────────────────────────────

    /// @notice Opens a new position: pulls volatile from user, deposits into vault, records stake
    function open(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        mapping(bytes32 => uint256) storage poolUserCount,
        bytes32 poolId,
        uint256 volatileAmount,
        uint256 minShares
    ) external {
        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        if (!pool.live) revert PoolNotLive();
        if (stakes[msg.sender][poolId].vaultShares != 0) revert PositionExists();
        if (volatileAmount == 0) revert ZeroAmount();

        IAzothVault vault = IAzothVault(pool.vault);
        IERC20 volatile_ = IERC20(pool.volatile);

        // Pull volatile from user
        volatile_.safeTransferFrom(msg.sender, address(this), volatileAmount);

        // Transfer to vault and deposit
        volatile_.forceApprove(address(vault), volatileAmount);
        volatile_.safeTransfer(address(vault), volatileAmount);
        uint256 sharesMinted = vault.depositFor(msg.sender, volatileAmount, minShares);

        // Record stake
        stakes[msg.sender][poolId] = IAzothHub.Stake({ depositedVolatile: volatileAmount, vaultShares: sharesMinted, openedAt: uint48(block.timestamp) });
        poolTotalDepositsVolatile[poolId] += volatileAmount;
        poolUserCount[poolId] += 1;

        emit IAzothHub.PositionOpened(msg.sender, poolId, volatileAmount, 0, sharesMinted);
    }

    // ─── close ─────────────────────────────────────────────────────────

    /// @notice Closes a position: withdraws all vault shares and returns volatile to the user
    function close(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        mapping(bytes32 => uint256) storage poolUserCount,
        bytes32 poolId,
        uint256 minVolatileOut
    ) external {
        IAzothHub.Stake memory stake = stakes[msg.sender][poolId];
        if (stake.vaultShares == 0) revert NoPosition();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IAzothVault vault = IAzothVault(pool.vault);

        uint256 volatileOut = vault.withdrawFor(msg.sender, stake.vaultShares, minVolatileOut);

        // Forward volatile to user
        if (volatileOut > 0) IERC20(pool.volatile).safeTransfer(msg.sender, volatileOut);

        uint256 deposited = stake.depositedVolatile;
        delete stakes[msg.sender][poolId];
        unchecked {
            poolTotalDepositsVolatile[poolId] -= deposited;
            poolUserCount[poolId] -= 1;
        }

        emit IAzothHub.PositionClosed(msg.sender, poolId, volatileOut, 0, 0);
    }

    // ─── reduce ────────────────────────────────────────────────────────

    /// @notice Partially reduces a position by removing shares and returning proportional volatile
    function reduce(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        mapping(bytes32 => uint256) storage poolTotalDepositsVolatile,
        bytes32 poolId,
        uint256 sharesToRemove,
        uint256 minVolatileOut
    ) external {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.vaultShares == 0) revert NoPosition();
        if (sharesToRemove == 0 || sharesToRemove >= stake.vaultShares) revert InvalidAmount();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IAzothVault vault = IAzothVault(pool.vault);

        uint256 volatileOut = vault.reduceFor(msg.sender, sharesToRemove, minVolatileOut);

        if (volatileOut > 0) IERC20(pool.volatile).safeTransfer(msg.sender, volatileOut);

        uint256 volReduction = stake.depositedVolatile * sharesToRemove / stake.vaultShares;
        stake.depositedVolatile -= volReduction;
        stake.vaultShares -= sharesToRemove;
        poolTotalDepositsVolatile[poolId] -= volReduction;

        emit IAzothHub.PositionReduced(msg.sender, poolId, sharesToRemove, volatileOut, 0, stake.vaultShares, 0);
    }

    // ─── topUp ─────────────────────────────────────────────────────────

    /// @notice Adds volatile and/or stable tokens to an existing position as extra collateral
    function topUp(HubState storage s, mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes, bytes32 poolId, uint256 amountA, uint256 amountB)
        external
    {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.vaultShares == 0) revert NoPosition();
        if (amountA == 0 && amountB == 0) revert ZeroAmounts();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IAzothVault vault = IAzothVault(pool.vault);

        // Pull tokens from user and transfer to vault
        if (amountA > 0) {
            IERC20(pool.volatile).safeTransferFrom(msg.sender, address(vault), amountA);
        }
        if (amountB > 0) {
            IERC20(pool.stable).safeTransferFrom(msg.sender, address(vault), amountB);
        }

        vault.topUpFor(msg.sender, amountA, amountB);

        // Refund any excess tokens the vault returned (ratio adjustment)
        if (amountA > 0) {
            uint256 excessA = IERC20(pool.volatile).balanceOf(address(this));
            if (excessA > 0) IERC20(pool.volatile).safeTransfer(msg.sender, excessA);
        }
        if (amountB > 0) {
            uint256 excessB = IERC20(pool.stable).balanceOf(address(this));
            if (excessB > 0) IERC20(pool.stable).safeTransfer(msg.sender, excessB);
        }

        emit IAzothHub.CollateralBoosted(msg.sender, poolId, amountA, amountB, 0);
    }

    // ─── payDown ───────────────────────────────────────────────────────

    /// @notice Repays stable debt on a position by pulling stables from the user
    function payDown(HubState storage s, mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes, bytes32 poolId, uint256 stableAmount)
        external
    {
        IAzothHub.Stake storage stake = stakes[msg.sender][poolId];
        if (stake.vaultShares == 0) revert NoPosition();
        if (stableAmount == 0) revert ZeroAmount();

        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IAzothVault vault = IAzothVault(pool.vault);

        // Pull stable from user and transfer to vault
        IERC20(pool.stable).safeTransferFrom(msg.sender, address(vault), stableAmount);
        vault.payDownFor(msg.sender, stableAmount);

        emit IAzothHub.DebtReduced(msg.sender, poolId, stableAmount, 0);
    }

    // ─── liquidate ─────────────────────────────────────────────────────

    /// @notice Liquidates an undercollateralized user: repays debt with caller's stables, seizes ALM collateral
    function liquidate(
        HubState storage s,
        mapping(address => mapping(bytes32 => IAzothHub.Stake)) storage stakes,
        bytes32 poolId,
        address user,
        uint256 repayAmount
    ) external {
        IAzothConfig.PoolEntry memory pool = s.config.getPool(poolId);
        IAzothVault vault = IAzothVault(pool.vault);

        // Pull stable from liquidator and transfer to vault
        IERC20(pool.stable).safeTransferFrom(msg.sender, address(vault), repayAmount);

        // Cache total collateral BEFORE liquidation decrements it
        uint256 preSeizeCollateral = vault.totalCollateralALM();
        uint256 almSeized = vault.liquidateFor(user, msg.sender, repayAmount);

        // Update user's stake to reflect seized collateral
        IAzothHub.Stake storage stake = stakes[user][poolId];
        if (stake.vaultShares > 0) {
            // Reduce shares proportionally (vault handles the actual collateral)
            uint256 sharesToBurn = preSeizeCollateral > 0 ? stake.vaultShares * almSeized / preSeizeCollateral : 0;
            stake.vaultShares -= sharesToBurn > stake.vaultShares ? stake.vaultShares : sharesToBurn;
        }

        emit IAzothHub.LiquidationTriggered(user, poolId, msg.sender, repayAmount, almSeized);
    }
}
