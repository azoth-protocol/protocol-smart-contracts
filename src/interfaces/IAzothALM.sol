// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { AzothALMLib } from "../core/engine/libs/AzothALMLib.sol";

interface IAzothALM {
    event LiquidityAdded(address indexed sender, address indexed recipient, uint256 minted, uint256 usedA, uint256 usedB);
    event LiquidityRemoved(address indexed sender, address indexed recipient, uint256 burned, uint256 gotA, uint256 gotB);
    event RangesUpdated(int24 tick, int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU);
    event FeeSplit(int24 tL, int24 tU, uint128 vaultA, uint128 vaultB, uint128 cdpA, uint128 cdpB, uint128 treasA, uint128 treasB);
    event RebalanceExecuted(int24 newAnchor, uint256 balA, uint256 balB, uint256 supply, bool swapped);
    event CdpFeesDrained(uint256 feeA, uint256 feeB);
    event TreasuryFeesDrained(address indexed dest, uint256 feeA, uint256 feeB);
    event EmergencyExit(uint256 recoveredA, uint256 recoveredB);
    event BalanceSnapshot(int24 tick, uint256 idleA, uint256 idleB, uint256 supply);

    /// @notice Deposits tokenA/tokenB and mints ALM shares to recipient
    function addLiquidity(uint256 maxA, uint256 maxB, uint256 minA, uint256 minB, address recipient)
        external
        returns (uint256 minted, uint256 usedA, uint256 usedB);
    /// @notice Burns ALM shares and returns proportional tokenA/tokenB
    function removeLiquidity(uint256 burnAmount, uint256 minA, uint256 minB, address recipient) external returns (uint256 gotA, uint256 gotB);
    /// @notice Rebalances all ranges around the current tick
    function executeRebalance() external;
    /// @notice Swaps tokens via router then rebalances all ranges
    function executeSwapRebalance(AzothALMLib.SwapInstruction calldata instruction) external;
    /// @notice Transfers accrued CDP fees to the lending contract
    function drainCdpFees() external returns (uint256 feeA, uint256 feeB);
    /// @notice Transfers accrued protocol fees to the given destination
    function drainTreasuryFees(address dest) external returns (uint256 feeA, uint256 feeB);
    /// @notice Withdraws all liquidity from Uniswap in an emergency
    function emergencyExitPool() external;
    /// @notice Reads raw storage slots for off-chain introspection
    function readSlots(bytes32[] calldata slots) external view returns (bytes32[] memory);
    /// @notice Returns total tokenA/tokenB across positions and idle balances
    function totalHoldings() external view returns (uint256 totalA, uint256 totalB);
    /// @notice Returns total holdings including the vault's share of uncollected fees
    function totalHoldingsWithFees() external view returns (uint256 totalA, uint256 totalB);
    /// @notice Returns the CDP's share of uncollected V3 fees, valued in stable token units
    function cdpPendingFeesInStable() external view returns (uint256);

    // ── Storage getters ──────────────────────────────────────
    /// @notice Wide range lower tick
    function wLower() external view returns (int24);
    /// @notice Wide range upper tick
    function wUpper() external view returns (int24);
    /// @notice Base range lower tick
    function bLower() external view returns (int24);
    /// @notice Base range upper tick
    function bUpper() external view returns (int24);
    /// @notice Limit range lower tick
    function lLower() external view returns (int24);
    /// @notice Limit range upper tick
    function lUpper() external view returns (int24);
    /// @notice Tick at which the last rebalance was anchored
    function anchorTick() external view returns (int24);
    /// @notice Timestamp of the last rebalance
    function lastRebalanceAt() external view returns (uint48);
    /// @notice Accrued tokenA fees owed to the treasury
    function treasuryOwedA() external view returns (uint128);
    /// @notice Accrued tokenB fees owed to the treasury
    function treasuryOwedB() external view returns (uint128);
    /// @notice Accrued tokenA fees owed to the CDP
    function cdpOwedA() external view returns (uint128);
    /// @notice Accrued tokenB fees owed to the CDP
    function cdpOwedB() external view returns (uint128);
}
