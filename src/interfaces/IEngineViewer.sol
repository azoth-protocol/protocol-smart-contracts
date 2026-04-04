// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IEngineViewer {
    /// @notice Returns combined tokenA/tokenB across all positions and idle balances
    function totalHoldings(bool roundUp) external view returns (uint256 totalA, uint256 totalB);
    /// @notice Returns undeployed tokenA balance (excluding reserved fees)
    function idleBalanceA() external view returns (uint256);
    /// @notice Returns undeployed tokenB balance (excluding reserved fees)
    function idleBalanceB() external view returns (uint256);
    /// @notice Returns tokenA/tokenB amounts in a specific tick range position
    function rangeHoldings(int24 lower, int24 upper, bool roundUp) external view returns (uint256, uint256);
    /// @notice Returns the current wide, base, and limit tick boundaries
    function activeRanges() external view returns (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU);
    /// @notice Returns the liquidity deployed in wide, base, and limit ranges
    function rangeLiquidities() external view returns (uint128 wideLiq, uint128 baseLiq, uint128 limitLiq);
    /// @notice Returns the current tick from the Uniswap pool
    function currentTick() external view returns (int24);
    /// @notice Returns the current sqrtPriceX96 from the Uniswap pool
    function currentSqrtPrice() external view returns (uint160);
    /// @notice Returns the ALM token price in USD (18 decimals)
    function tokenPriceUSD() external view returns (uint256);
    /// @notice Returns the ALM token price denominated in tokenA (18 decimals)
    function tokenPriceInA() external view returns (uint256);
    /// @notice Returns the ALM token price denominated in tokenB (18 decimals)
    function tokenPriceInB() external view returns (uint256);
    /// @notice Returns the total vault value in USD (18 decimals)
    function totalValueUSD() external view returns (uint256);
    /// @notice Returns total ALM tokens minted
    function totalMinted() external view returns (uint256);
    /// @notice Returns total uncollected trading fees across all ranges
    function grossPendingFees() external view returns (uint128 feeA, uint128 feeB);
    /// @notice Returns the CDP's share of uncollected pending fees
    function cdpPendingFees() external view returns (uint128 feeA, uint128 feeB);
    /// @notice Returns the treasury's share of uncollected pending fees
    function treasuryPendingFees() external view returns (uint128 feeA, uint128 feeB);
    /// @notice Returns the vault depositors' share of uncollected pending fees
    function vaultPendingFees() external view returns (uint128 feeA, uint128 feeB);
    /// @notice Returns already-collected fees owed to the CDP
    function cdpOwedFees() external view returns (uint128 owedA, uint128 owedB);
    /// @notice Returns already-collected fees owed to the treasury
    function treasuryOwedFees() external view returns (uint128 owedA, uint128 owedB);
    /// @notice Returns the tick at which the last rebalance was anchored
    function anchorTick() external view returns (int24);
    /// @notice Returns the timestamp of the last rebalance
    function lastRebalanceTimestamp() external view returns (uint48);
    /// @notice Returns seconds remaining before a rebalance is allowed
    function cooldownRemaining() external view returns (uint256);
    /// @notice Checks if a rebalance can execute (cooldown and tick movement)
    function isRebalanceReady() external view returns (bool ready, string memory reason);
    /// @notice Returns the TWAP tick over the configured observation window
    function twapTick() external view returns (int24);
    /// @notice Simulates a deposit and returns expected shares and tokens used
    function previewDeposit(uint256 maxA, uint256 maxB) external view returns (uint256 willMint, uint256 willUseA, uint256 willUseB);
    /// @notice Simulates a withdrawal and returns expected tokenA/tokenB received
    function previewWithdraw(uint256 burnAmount) external view returns (uint256 willGetA, uint256 willGetB);
    /// @notice Returns the current tokenB-per-tokenA ratio for deposits (18 decimals)
    function depositRatio() external view returns (uint256 bPerA);
}
