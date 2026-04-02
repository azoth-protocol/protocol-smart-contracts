// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IEngineViewer {
    function totalHoldings(bool roundUp) external view returns (uint256 totalA, uint256 totalB);
    function idleBalanceA() external view returns (uint256);
    function idleBalanceB() external view returns (uint256);
    function rangeHoldings(int24 lower, int24 upper, bool roundUp) external view returns (uint256, uint256);
    function activeRanges() external view returns (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU);
    function rangeLiquidities() external view returns (uint128 wideLiq, uint128 baseLiq, uint128 limitLiq);
    function currentTick() external view returns (int24);
    function currentSqrtPrice() external view returns (uint160);
    function tokenPriceUSD() external view returns (uint256);
    function tokenPriceInA() external view returns (uint256);
    function tokenPriceInB() external view returns (uint256);
    function totalValueUSD() external view returns (uint256);
    function totalMinted() external view returns (uint256);
    function grossPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function cdpPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function treasuryPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function vaultPendingFees() external view returns (uint128 feeA, uint128 feeB);
    function cdpOwedFees() external view returns (uint128 owedA, uint128 owedB);
    function treasuryOwedFees() external view returns (uint128 owedA, uint128 owedB);
    function anchorTick() external view returns (int24);
    function lastRebalanceTimestamp() external view returns (uint48);
    function cooldownRemaining() external view returns (uint256);
    function isRebalanceReady() external view returns (bool ready, string memory reason);
    function twapTick() external view returns (int24);
    function previewDeposit(uint256 maxA, uint256 maxB) external view returns (uint256 willMint, uint256 willUseA, uint256 willUseB);
    function previewWithdraw(uint256 burnAmount) external view returns (uint256 willGetA, uint256 willGetB);
    function depositRatio() external view returns (uint256 bPerA);
}
