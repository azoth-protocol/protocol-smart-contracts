// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ArcanumLib
/// @notice Pure math helpers for Arcanum — fee accrual, collateral-ratio calculations,
///         and liquidation sizing. No storage access; callers pass values from state.
library ArcanumLib {
    uint256 internal constant WAD = 1e18;

    // ═══════════════════════════════════════════════════════════
    //                   SUPPLIER FEES
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute unclaimed fees owed to a supplier.
    ///         Uses the standard "accumulated-fee-per-token" pattern (like Synthetix rewards).
    /// @param supplied        Supplier's deposited stable balance in native decimals.
    /// @param accFeePerSupply Global accumulated fee per unit of supply, scaled by WAD.
    /// @param feeDebt         Supplier's recorded debt snapshot (prevents double-counting).
    /// @return pending        Unclaimed fee amount in native decimals.
    function pendingFees(uint256 supplied, uint256 accFeePerSupply, uint256 feeDebt) external pure returns (uint256 pending) {
        if (supplied == 0) return 0;
        pending = (supplied * accFeePerSupply) / WAD - feeDebt;
    }

    /// @notice Compute the new fee-debt snapshot after a balance change (supply/withdraw/claim).
    ///         Store the return value in `supplierFeeDebt[supplier]` immediately after calling.
    /// @param supplied        Supplier's new balance after the operation.
    /// @param accFeePerSupply Current global accumulator.
    /// @return newFeeDebt     Updated debt snapshot.
    function newFeeDebt(uint256 supplied, uint256 accFeePerSupply) external pure returns (uint256) {
        return (supplied * accFeePerSupply) / WAD;
    }

    // ═══════════════════════════════════════════════════════════
    //                  COLLATERAL RATIO
    // ═══════════════════════════════════════════════════════════

    /// @notice Compute the collateral ratio for a borrower position.
    ///         Returns `type(uint256).max` when there is no debt (i.e., infinitely healthy).
    /// @param collValueUSD  Current USD value of posted ALM collateral (WAD).
    /// @param debtValueUSD  Current USD value of outstanding debt (WAD).
    /// @return cr           Collateral ratio in WAD (e.g. 1.5e18 = 150%).
    function collateralRatio(uint256 collValueUSD, uint256 debtValueUSD) external pure returns (uint256 cr) {
        if (debtValueUSD == 0) return type(uint256).max;
        cr = (collValueUSD * WAD) / debtValueUSD;
    }

    /// @notice Convert a stable amount to its USD value (WAD).
    /// @param amount         Stable token amount in native decimals.
    /// @param price          Stable-asset price in WAD.
    /// @param stableDecimals Native decimals of the stable token.
    /// @return usd           USD value in WAD.
    function stableToUSD(uint256 amount, uint256 price, uint8 stableDecimals) external pure returns (uint256 usd) {
        usd = (amount * price) / (10 ** stableDecimals);
    }

    // ═══════════════════════════════════════════════════════════
    //                    LIQUIDATION MATH
    // ═══════════════════════════════════════════════════════════

    /// @notice Calculate how many ALM shares to seize from a borrower during liquidation.
    ///         Seize value = debt repaid + liquidation bonus. Capped at total collateral.
    /// @param debtToRepay        Stable debt amount being repaid (native decimals).
    /// @param debtValueUSD       USD value of `debtToRepay` (WAD).
    /// @param totalCollValueUSD  USD value of all collateral held by the borrower (WAD).
    /// @param totalCollateral    ALM shares held as collateral (raw LP units).
    /// @param liquidationBonus   Bonus in basis points (e.g. 500 = 5%).
    /// @param bp                 Basis point denominator (10_000).
    /// @return almSharesToSeize  Number of ALM LP shares to transfer to the liquidator.
    function calcSeizeAmount(
        uint256 debtToRepay,
        uint256 debtValueUSD,
        uint256 totalCollValueUSD,
        uint256 totalCollateral,
        uint256 liquidationBonus,
        uint256 bp
    ) external pure returns (uint256 almSharesToSeize) {
        // Single-step: seizeValue = debtValueUSD * (bp + bonus) / bp
        // shares = seizeValue * totalCollateral / totalCollValueUSD
        // Combined to avoid intermediate precision loss:
        almSharesToSeize = Math.mulDiv(debtValueUSD * (bp + liquidationBonus), totalCollateral, bp * totalCollValueUSD);

        // Never seize more than the borrower actually holds
        if (almSharesToSeize > totalCollateral) almSharesToSeize = totalCollateral;

        // Silence unused-parameter warning for debtToRepay — it informs context only
        debtToRepay;
    }
}
