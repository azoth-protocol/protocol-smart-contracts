// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EngineRebalancer } from "../core/engine/libs/EngineRebalancer.sol";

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

    function addLiquidity(uint256 maxA, uint256 maxB, uint256 minA, uint256 minB, address recipient)
        external
        returns (uint256 minted, uint256 usedA, uint256 usedB);
    function removeLiquidity(uint256 burnAmount, uint256 minA, uint256 minB, address recipient) external returns (uint256 gotA, uint256 gotB);
    function executeRebalance() external;
    function executeSwapRebalance(EngineRebalancer.SwapInstruction calldata instruction) external;
    function drainCdpFees() external returns (uint256 feeA, uint256 feeB);
    function drainTreasuryFees(address dest) external returns (uint256 feeA, uint256 feeB);
    function emergencyExitPool() external;
    function readSlots(bytes32[] calldata slots) external view returns (bytes32[] memory);
    function totalHoldings() external view returns (uint256 totalA, uint256 totalB);
    function totalHoldingsWithFees() external view returns (uint256 totalA, uint256 totalB);

    // ── Storage getters ──────────────────────────────────────
    function wLower() external view returns (int24);
    function wUpper() external view returns (int24);
    function bLower() external view returns (int24);
    function bUpper() external view returns (int24);
    function lLower() external view returns (int24);
    function lUpper() external view returns (int24);
    function anchorTick() external view returns (int24);
    function lastRebalanceAt() external view returns (uint48);
    function treasuryOwedA() external view returns (uint128);
    function treasuryOwedB() external view returns (uint128);
    function cdpOwedA() external view returns (uint128);
    function cdpOwedB() external view returns (uint128);
}
