// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../../../interfaces/IAzothCDP.sol";
import { LendingAccounting } from "./LendingAccounting.sol";
import { PriceFetcher } from "../../../libraries/PriceFetcher.sol";
import { TokenMath } from "../../../libraries/TokenMath.sol";

library LendingCore {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error ExistingDebt();
    error ZeroAmount();
    error InsufficientPool();
    error MaxUtilization();
    error ExceedsCollateral();
    error SettleDebtFirst();
    error Undercollateralized();
    error ZeroMinted();
    error NoDebt();
    error NotLiquidatable();

    struct CDPState {
        IAzothConfig config;
        bytes32 poolId;
        IAzothALM engine;
        IERC20 stableToken;
        uint8 stableDecimals;
        uint256 poolDeposits;
        uint256 poolBorrowed;
        uint256 poolAvailable;
        uint256 earnedFeesStable;
        uint256 totalCollateralALM;
        uint256 totalOwedStable;
    }

    struct DebtEntry {
        uint256 collateralALM;
        uint256 owedStable;
    }

    // ─── openDebt ────────────────────────────────────────────────────

    function openDebt(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 stableAmount) external {
        if (debts[user].owedStable != 0) revert ExistingDebt();
        if (stableAmount == 0) revert ZeroAmount();
        if (s.poolAvailable < stableAmount) revert InsufficientPool();

        uint24 maxUtil = s.config.maxUtilizationBps();
        if ((s.poolBorrowed + stableAmount) * 10000 / s.poolDeposits > maxUtil) revert MaxUtilization();

        s.poolBorrowed += stableAmount;
        s.poolAvailable -= stableAmount;
        debts[user].owedStable = stableAmount;
        s.totalOwedStable += stableAmount;

        s.stableToken.safeTransfer(msg.sender, stableAmount);

        emit IAzothCDP.DebtOpened(user, stableAmount);
    }

    // ─── lockCollateral ──────────────────────────────────────────────

    function lockCollateral(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 almAmount) external {
        if (almAmount == 0) revert ZeroAmount();

        IERC20(address(s.engine)).safeTransferFrom(msg.sender, address(this), almAmount);

        debts[user].collateralALM += almAmount;
        s.totalCollateralALM += almAmount;

        emit IAzothCDP.CollateralLocked(user, almAmount, debts[user].collateralALM);
    }

    // ─── settleDebt ──────────────────────────────────────────────────

    function settleDebt(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 stableAmount) external {
        uint256 owed = debts[user].owedStable;
        if (stableAmount > owed) stableAmount = owed;
        if (stableAmount == 0) revert ZeroAmount();

        s.stableToken.safeTransferFrom(msg.sender, address(this), stableAmount);

        s.poolBorrowed -= stableAmount;
        s.poolAvailable += stableAmount;
        debts[user].owedStable -= stableAmount;
        s.totalOwedStable -= stableAmount;

        emit IAzothCDP.DebtSettled(user, stableAmount, debts[user].owedStable);
    }

    // ─── unlockCollateral ────────────────────────────────────────────

    function unlockCollateral(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 almAmount) external {
        DebtEntry storage d = debts[user];
        if (almAmount > d.collateralALM) revert ExceedsCollateral();

        if (d.owedStable > 0) {
            uint256 remaining = d.collateralALM - almAmount;
            if (remaining == 0) {
                // Allow the Hub to unlock all collateral atomically (it settles debt in the same tx)
                if (msg.sender != s.config.hub()) revert SettleDebtFirst();
            } else {
                // Ensure remaining collateral keeps CR above liquidation threshold
                IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
                uint256 almPrice = _computeALMPrice(s, p);
                uint256 stablePrice = PriceFetcher.readUSD(p.feedStable);

                uint256 hf =
                    LendingAccounting.computeHealthFactor(remaining, almPrice, d.owedStable, stablePrice, s.stableDecimals, s.config.liquidationThresholdBps());
                if (hf < 1e18) revert Undercollateralized();
            }
        }

        d.collateralALM -= almAmount;
        s.totalCollateralALM -= almAmount;

        IERC20(address(s.engine)).safeTransfer(msg.sender, almAmount);

        emit IAzothCDP.CollateralUnlocked(user, almAmount, d.collateralALM);
    }

    // ─── boostCollateral ─────────────────────────────────────────────

    function boostCollateral(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 amtA, uint256 amtB)
        external
        returns (uint256 almMinted)
    {
        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        IERC20 tokenA = IERC20(p.volatile);
        IERC20 tokenB = IERC20(p.stable);

        if (amtA > 0) tokenA.safeTransferFrom(msg.sender, address(this), amtA);
        if (amtB > 0) tokenB.safeTransferFrom(msg.sender, address(this), amtB);

        tokenA.forceApprove(address(s.engine), amtA);
        tokenB.forceApprove(address(s.engine), amtB);

        (almMinted,,) = s.engine.addLiquidity(amtA, amtB, 0, 0, address(this));
        if (almMinted == 0) revert ZeroMinted();

        debts[user].collateralALM += almMinted;
        s.totalCollateralALM += almMinted;

        emit IAzothCDP.CollateralBoosted(user, amtA, amtB, almMinted);
    }

    // ─── seize (liquidation) ─────────────────────────────────────────

    function seize(CDPState storage s, mapping(address => DebtEntry) storage debts, address user, uint256 repayAmount) external returns (uint256 almTaken) {
        DebtEntry storage d = debts[user];
        uint256 collateral = d.collateralALM;
        uint256 owed = d.owedStable;
        if (owed == 0) revert NoDebt();

        // Check health factor
        IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
        uint256 almPrice = _computeALMPrice(s, p);
        uint256 stablePrice = PriceFetcher.readUSD(p.feedStable);
        uint24 liqThreshold = s.config.liquidationThresholdBps();

        uint256 hf = LendingAccounting.computeHealthFactor(collateral, almPrice, owed, stablePrice, s.stableDecimals, liqThreshold);
        if (hf >= 1e18) revert NotLiquidatable();

        // Cap repayAmount at maxLiquidationCloseBps % of debt
        uint16 maxCloseBps = s.config.maxLiquidationCloseBps();
        uint256 maxRepay = owed * uint256(maxCloseBps) / 10000;
        if (repayAmount > maxRepay) repayAmount = maxRepay;
        if (repayAmount > owed) repayAmount = owed;

        // Compute ALM to seize:
        //   repayValueUSD = normalize(repayAmount, stableDec) * stablePrice / 1e18
        //   seizeValueUSD = repayValueUSD * (10000 + bonus) / 10000
        //   almToSeize = seizeValueUSD * 1e18 / almPrice
        uint16 bonus = s.config.liquidationBonusBps();
        uint256 repayUSD = TokenMath.normalize(repayAmount, s.stableDecimals) * stablePrice / 1e18;
        uint256 seizeUSD = repayUSD * (10000 + uint256(bonus)) / 10000;
        almTaken = seizeUSD * 1e18 / almPrice;

        // Cap at user's total collateral
        if (almTaken > collateral) almTaken = collateral;

        // Pull USDC from liquidator
        s.stableToken.safeTransferFrom(msg.sender, address(this), repayAmount);

        // Update debt
        d.owedStable -= repayAmount;
        s.totalOwedStable -= repayAmount;
        s.poolBorrowed -= repayAmount;
        s.poolAvailable += repayAmount;

        // Update collateral
        d.collateralALM -= almTaken;
        s.totalCollateralALM -= almTaken;

        // Transfer ALM to liquidator
        IERC20(address(s.engine)).safeTransfer(msg.sender, almTaken);

        emit IAzothCDP.PositionSeized(user, msg.sender, repayAmount, almTaken, d.owedStable, d.collateralALM);

        // Bad debt: collateral exhausted but debt remains — absorb from fees first
        if (d.collateralALM == 0 && d.owedStable > 0) {
            uint256 badDebt = d.owedStable;
            uint256 fromFees = badDebt > s.earnedFeesStable ? s.earnedFeesStable : badDebt;
            s.earnedFeesStable -= fromFees;
            s.poolDeposits -= (badDebt - fromFees);
            s.poolBorrowed -= badDebt;
            s.totalOwedStable -= badDebt;
            d.owedStable = 0;

            emit IAzothCDP.BadDebt(user, badDebt);
        }
    }

    // ─── ALM price helper ─────────────────────────────────────────────

    /// @dev Compute the USD price of 1 ALM token (WAD) from the ALM's underlying
    ///      holdings and Chainlink feeds. Falls back to the volatile feed price
    ///      if the ALM has no supply (should not happen in practice).
    function _computeALMPrice(CDPState storage s, IAzothConfig.PoolEntry memory p) private view returns (uint256 priceWAD) {
        uint256 supply = IERC20(address(s.engine)).totalSupply();
        if (supply == 0) {
            // Fallback: use volatile token price (should never reach here)
            return PriceFetcher.readUSD(p.feedVolatile);
        }

        (uint256 holdingsA, uint256 holdingsB) = s.engine.totalHoldings();

        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        // holdingsA is in volatile decimals, holdingsB is in stable decimals
        // Normalize both to WAD then multiply by price to get USD value in WAD
        uint256 valueA = TokenMath.normalize(holdingsA, p.decimalsVolatile) * volPrice / 1e18;
        uint256 valueB = TokenMath.normalize(holdingsB, p.decimalsStable) * stabPrice / 1e18;

        // pricePerALM = totalValueUSD * 1e18 / supply  (both numerator and supply in WAD)
        priceWAD = (valueA + valueB) * 1e18 / supply;
    }
}
