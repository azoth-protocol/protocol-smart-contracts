// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { AzothErrors } from "../libraries/AzothErrors.sol";

/// @title PythiaLib
/// @notice Pure and view helpers for Pythia — Chainlink answer normalization,
///         staleness validation, and USD value computation.
library PythiaLib {
    // ═══════════════════════════════════════════════════════════
    //                     PRICE VALIDATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Validate a Chainlink round answer: price must be positive and freshness
    ///         must be within the configured heartbeat window.
    /// @param price      Raw `answer` from `latestRoundData()`.
    /// @param updatedAt  Timestamp of the round from `latestRoundData()`.
    /// @param heartbeat  Maximum allowed age in seconds (e.g. 86400 = 24 h).
    function validateAnswer(int256 price, uint256 updatedAt, uint256 heartbeat) external view {
        if (price <= 0) revert AzothErrors.InvalidPrice();
        if (block.timestamp - updatedAt > heartbeat) revert AzothErrors.StalePrice();
    }

    // ═══════════════════════════════════════════════════════════
    //                    PRICE NORMALIZATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Normalize a Chainlink price to 18-decimal WAD precision.
    ///         Chainlink feeds typically use 8 decimals; this scales to 1e18.
    /// @param answer      Positive price from Chainlink (already validated).
    /// @param feedDecimals Decimal count reported by the Chainlink aggregator.
    /// @return priceWAD   Price in WAD (e.g. ETH at $3000 → 3000e18).
    function normalizePrice(int256 answer, uint8 feedDecimals) external pure returns (uint256 priceWAD) {
        priceWAD = uint256(answer) * (10 ** (18 - feedDecimals));
    }

    // ═══════════════════════════════════════════════════════════
    //                    VALUE CALCULATION
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute the USD value of a token amount given its oracle price.
    /// @param amount        Token amount in native decimals (e.g. 1e18 for 1 WETH).
    /// @param priceWAD      Token price in WAD returned by `normalizePrice`.
    /// @param tokenDecimals Native decimal count of the token.
    /// @return valueUSD     USD value in WAD (e.g. $3000 → 3000e18).
    function tokenValueUSD(uint256 amount, uint256 priceWAD, uint8 tokenDecimals) external pure returns (uint256 valueUSD) {
        valueUSD = (amount * priceWAD) / (10 ** tokenDecimals);
    }
}
