// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title AthanorLib
/// @notice Pure math helpers for Athanor — price conversions, equity calculations,
///         and token ordering utilities. All functions are stateless; callers supply
///         the necessary prices and decimals from oracle + contract state.
library AthanorLib {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BP = 10_000;

    // ═══════════════════════════════════════════════════════════
    //                      EQUITY MATH
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute vault equity in USD (WAD).
    ///         equity = collateral value − debt value, floored at zero.
    /// @param collValueUSD   Oracle-valued ALM collateral in WAD (e.g. 6000e18 for $6,000).
    /// @param debtAmount     Outstanding stable debt in native decimals (e.g. 3000e6 for USDC).
    /// @param stablePrice    Stable-asset price in WAD (e.g. 1e18 for $1.00).
    /// @param stableDecimals Native decimals of the stable token (e.g. 6 for USDC).
    /// @return equityUSD     Net equity in WAD.
    function totalEquityUSD(uint256 collValueUSD, uint256 debtAmount, uint256 stablePrice, uint8 stableDecimals) internal pure returns (uint256 equityUSD) {
        uint256 debtValueUSD = (debtAmount * stablePrice) / (10 ** stableDecimals);
        equityUSD = collValueUSD > debtValueUSD ? collValueUSD - debtValueUSD : 0;
    }

    // ═══════════════════════════════════════════════════════════
    //                    PRICE CONVERSIONS
    // ═══════════════════════════════════════════════════════════

    /// @notice Convert a volatile-token amount to the equivalent stable amount at current prices.
    ///         Used to determine how much stablecoin to borrow when a user deposits.
    /// @param volatileAmount  Volatile tokens in native decimals (e.g. 1e18 for 1 WETH).
    /// @param volatilePrice   Volatile-token price in WAD.
    /// @param volatileDecimals Native decimals of the volatile token (e.g. 18 for WETH).
    /// @param stableDecimals  Native decimals of the stable token (e.g. 6 for USDC).
    /// @return stableAmount   Equivalent stable amount in native decimals.
    function toStableAmount(uint256 volatileAmount, uint256 volatilePrice, uint8 volatileDecimals, uint8 stableDecimals)
        internal
        pure
        returns (uint256 stableAmount)
    {
        uint256 usdValue = (volatileAmount * volatilePrice) / (10 ** volatileDecimals);
        stableAmount = (usdValue * (10 ** stableDecimals)) / WAD;
    }

    /// @notice Compute how many volatile tokens are equivalent to a given stable amount.
    ///         Used to estimate the volatile cost of repaying debt via a swap.
    /// @param stableAmount    Stable tokens in native decimals.
    /// @param stablePrice     Stable-asset price in WAD.
    /// @param stableDecimals  Stable token decimals.
    /// @param volatilePrice   Volatile-token price in WAD.
    /// @param volatileDecimals Volatile token decimals.
    /// @return equiv          Equivalent volatile amount in native decimals.
    function stableToVolatileEquiv(uint256 stableAmount, uint256 stablePrice, uint8 stableDecimals, uint256 volatilePrice, uint8 volatileDecimals)
        internal
        pure
        returns (uint256 equiv)
    {
        uint256 usdValue = (stableAmount * stablePrice) / (10 ** stableDecimals);
        equiv = (usdValue * (10 ** volatileDecimals)) / volatilePrice;
    }

    /// @notice Oracle-based minimum volatile output for a stable → volatile swap after slippage.
    /// @param stableAmount    Stable tokens in native decimals.
    /// @param stablePrice     Stable-asset price in WAD.
    /// @param stableDecimals  Stable token decimals.
    /// @param volatilePrice   Volatile-token price in WAD.
    /// @param volatileDecimals Volatile token decimals.
    /// @param slippageBps     Allowed slippage in basis points (e.g. 50 = 0.5%).
    /// @return minOut         Minimum acceptable volatile amount in native decimals.
    function stableToVolatileMin(
        uint256 stableAmount,
        uint256 stablePrice,
        uint8 stableDecimals,
        uint256 volatilePrice,
        uint8 volatileDecimals,
        uint256 slippageBps
    ) internal pure returns (uint256 minOut) {
        uint256 equiv = stableToVolatileEquiv(stableAmount, stablePrice, stableDecimals, volatilePrice, volatileDecimals);
        minOut = (equiv * (BP - slippageBps)) / BP;
    }

    // ═══════════════════════════════════════════════════════════
    //                    TOKEN ORDERING
    // ═══════════════════════════════════════════════════════════

    /// @notice Sort (volatile, stable) into Uniswap's canonical (token0, token1) order.
    /// @param volatileIsToken0  True if the volatile asset is token0 in the pool.
    /// @param volatileAmt       Volatile token amount.
    /// @param stableAmt         Stable token amount.
    /// @return amt0             Amount for token0.
    /// @return amt1             Amount for token1.
    function sortAmounts(bool volatileIsToken0, uint256 volatileAmt, uint256 stableAmt) internal pure returns (uint256 amt0, uint256 amt1) {
        (amt0, amt1) = volatileIsToken0 ? (volatileAmt, stableAmt) : (stableAmt, volatileAmt);
    }

    /// @notice Unsort Uniswap's (token0, token1) back into (volatile, stable).
    /// @param volatileIsToken0  True if the volatile asset is token0 in the pool.
    /// @param amt0              Pool token0 amount.
    /// @param amt1              Pool token1 amount.
    /// @return volatileAmt      Volatile token amount.
    /// @return stableAmt        Stable token amount.
    function unsortAmounts(bool volatileIsToken0, uint256 amt0, uint256 amt1) internal pure returns (uint256 volatileAmt, uint256 stableAmt) {
        (volatileAmt, stableAmt) = volatileIsToken0 ? (amt0, amt1) : (amt1, amt0);
    }
}
