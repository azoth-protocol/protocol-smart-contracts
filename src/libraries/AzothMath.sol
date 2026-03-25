// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title AzothMath
/// @notice Decimal-safe math for converting between token amounts and USD values.
/// All USD values and prices use WAD (1e18) precision.
library AzothMath {
    uint256 internal constant WAD = 1e18;

    /// @notice Convert a token amount to its USD value in WAD.
    /// @param amount Token amount in native decimals (e.g., 1e18 for 1 WETH, 1e6 for 1 USDC)
    /// @param price USD price per token in WAD (e.g., 3000e18 for ETH at $3000)
    /// @param decimals Token's native decimal count (e.g., 18 for WETH, 6 for USDC)
    /// @return USD value in WAD
    function toUSD(uint256 amount, uint256 price, uint8 decimals) internal pure returns (uint256) {
        return (amount * price) / (10 ** decimals);
    }

    /// @notice Convert a USD value (WAD) to a token amount in native decimals.
    /// @param usdValue USD value in WAD
    /// @param price USD price per token in WAD
    /// @param decimals Token's native decimal count
    /// @return Token amount in native decimals
    function fromUSD(uint256 usdValue, uint256 price, uint8 decimals) internal pure returns (uint256) {
        return (usdValue * (10 ** decimals)) / price;
    }

    /// @notice Convert an amount of one token to the equivalent amount of another.
    /// @param amount Amount of source token in native decimals
    /// @param fromPrice Source token price in WAD
    /// @param fromDecimals Source token decimals
    /// @param toPrice Target token price in WAD
    /// @param toDecimals Target token decimals
    /// @return Equivalent amount of target token in native decimals
    function convert(uint256 amount, uint256 fromPrice, uint8 fromDecimals, uint256 toPrice, uint8 toDecimals) internal pure returns (uint256) {
        uint256 usdValue = toUSD(amount, fromPrice, fromDecimals);
        return fromUSD(usdValue, toPrice, toDecimals);
    }
}
