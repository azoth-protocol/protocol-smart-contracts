// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { TokenMath } from "../../../libraries/TokenMath.sol";

library LendingAccounting {
    /// @notice Compute total assets backing the ERC4626 vault.
    ///         For now: poolAvailable + poolBorrowed + earnedFeesStable.
    ///         Pending CDP fees from ALM can be added later.
    function computeTotalAssets(uint256 poolAvailable, uint256 poolBorrowed, uint256 earnedFeesStable) external pure returns (uint256) {
        return poolAvailable + poolBorrowed + earnedFeesStable;
    }

    /// @notice Compute health factor for a debt position.
    /// @param collateralALM   ALM collateral amount (18 decimals)
    /// @param almPriceWAD     ALM token price in USD (WAD, 18 decimals)
    /// @param owedStable      Stable debt in native decimals
    /// @param stablePriceWAD  Stable token price in USD (WAD, 18 decimals)
    /// @param stableDecimals  Decimal places for the stable token (e.g. 6)
    /// @param liqThresholdBps Liquidation threshold in basis points (e.g. 8000 = 80%)
    /// @return healthFactor   WAD-scaled health factor. < 1e18 means liquidatable.
    function computeHealthFactor(
        uint256 collateralALM,
        uint256 almPriceWAD,
        uint256 owedStable,
        uint256 stablePriceWAD,
        uint8 stableDecimals,
        uint24 liqThresholdBps
    ) external pure returns (uint256 healthFactor) {
        if (owedStable == 0) return type(uint256).max;

        // collateralUSD in WAD: ALM is 18 dec so normalize is identity
        uint256 collateralUSD = collateralALM * almPriceWAD / 1e18;

        // debtUSD in WAD: normalize stable to 18 dec then multiply by price
        uint256 debtUSD = TokenMath.normalize(owedStable, stableDecimals) * stablePriceWAD / 1e18;

        // healthFactor = collateralUSD * 1e18 / (debtUSD * liqThresholdBps / 10000)
        // Rearranged to avoid intermediate truncation:
        //   = collateralUSD * 1e18 * 10000 / (debtUSD * liqThresholdBps)
        healthFactor = collateralUSD * 1e18 * 10000 / (debtUSD * uint256(liqThresholdBps));
    }
}
