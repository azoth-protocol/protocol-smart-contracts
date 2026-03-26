// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

/// @title AzothErrors — Shared custom errors for the Azoth protocol.
library AzothErrors {
    // ═══════════════════ COMMON ═══════════════════
    error NotOwner();
    error NotKeeper();
    error NotVault();
    error NotPool();
    error NotAuthorized();
    error ZeroAddress();
    error ZeroAmount();

    // ═══════════════════ ORACLE ═══════════════════
    error OracleNotSet();
    error InvalidPrice();
    error StalePrice();

    // ═══════════════════ ALM ═══════════════════
    error InvalidRecipient();
    error ZeroDeposit();
    error ZeroShares();
    error SlippageAmount0();
    error SlippageAmount1();
    error MaxSupplyExceeded();
    error RebalanceTooSoon();
    error TwapDeviation();
    error ZeroSwapper();
    error ZeroCross();
    error SwapFailed();
    error SlippageExceeded();
    error FeeShareTooHigh();

    // ═══════════════════ ROUTER ═══════════════════
    error InvalidPool();
    error PoolDeactivated();

    // ═══════════════════ CDP ═══════════════════
    error InsufficientSupply();
    error InsufficientLiquidity();
    error InsufficientCollateral();
    error CRTooLow();
    error PositionHealthy();
    error ExceedsDebt();
    error NoDebt();
    error ALMCallFailed();
    error ExceedsBounds();
    error VaultInsolvent();
}
