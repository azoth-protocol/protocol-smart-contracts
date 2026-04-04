// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IAzothConfig } from "../interfaces/IAzothConfig.sol";
import { IAzothHub } from "../interfaces/IAzothHub.sol";
import { IAzothVault } from "../interfaces/IAzothVault.sol";
import { IEngineViewer } from "../interfaces/IEngineViewer.sol";
import { ILendingViewer } from "../interfaces/ILendingViewer.sol";
import { IHubViewer } from "../interfaces/IHubViewer.sol";
import { IAzothLens } from "../interfaces/IAzothLens.sol";
import { PriceFetcher } from "../libraries/PriceFetcher.sol";
import { TokenMath } from "../libraries/TokenMath.sol";
import { IAzothALM } from "../interfaces/IAzothALM.sol";
import { IAzothCDP } from "../interfaces/IAzothCDP.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { LendingAccounting } from "../core/lending/libs/LendingAccounting.sol";
import { AzothLensLib } from "./libs/AzothLensLib.sol";

/// @title AzothLens — Single view point for every protocol contract
contract AzothLens is IAzothLens {
    IAzothConfig public immutable config;
    IHubViewer public immutable hubViewer;

    /// @notice Deploys the lens with references to config and hub viewer
    constructor(address _config, address _hubViewer) {
        config = IAzothConfig(_config);
        hubViewer = IHubViewer(_hubViewer);
    }

    // ═══════════════════════════════════════════════════════════════
    //  INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════════════

    /// @notice Fetches pool entry from config
    function _pool(bytes32 poolId) private view returns (IAzothConfig.PoolEntry memory) {
        return config.getPool(poolId);
    }

    /// @notice Casts the engine viewer address from a pool entry
    function _ev(IAzothConfig.PoolEntry memory p) private pure returns (IEngineViewer) {
        return IEngineViewer(p.engineViewer);
    }

    /// @notice Casts the lending viewer address from a pool entry
    function _lv(IAzothConfig.PoolEntry memory p) private pure returns (ILendingViewer) {
        return ILendingViewer(p.lendingViewer);
    }

    /// @notice Casts the ALM engine address from a pool entry
    function _alm(IAzothConfig.PoolEntry memory p) private pure returns (IAzothALM) {
        return IAzothALM(p.engine);
    }

    /// @notice Casts the CDP lending address from a pool entry
    function _cdp(IAzothConfig.PoolEntry memory p) private pure returns (IAzothCDP) {
        return IAzothCDP(p.lending);
    }

    /// @notice Casts the vault address from a pool entry
    function _vault(IAzothConfig.PoolEntry memory p) private pure returns (IAzothVault) {
        return IAzothVault(p.vault);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PROTOCOL-WIDE
    // ═══════════════════════════════════════════════════════════════

    /// @notice Aggregates TVL, supply, borrow, fees, and position counts across all pools
    function protocolSnapshot() external view override returns (ProtocolSnapshot memory snap) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        snap.activePools = len;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = _pool(pools[i]);
            IEngineViewer ev = _ev(p);
            IAzothCDP cdp = _cdp(p);
            snap.totalValueLockedUSD += ev.totalValueUSD();
            snap.totalStableSupplied += cdp.poolDeposits();
            snap.totalStableBorrowed += cdp.poolBorrowed();
            snap.totalStableAvailable += cdp.poolAvailable();
            snap.totalFeesEarnedUSD += cdp.earnedFeesStable();
            snap.activePositions += hubViewer.poolActiveUsers(pools[i]);
            unchecked {
                ++i;
            }
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  CONFIG
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns global config parameters and the pool entry for a given pool
    function configSnapshot(bytes32 poolId) external view returns (AzothLensLib.ConfigSnapshot memory, IAzothConfig.PoolEntry memory) {
        return (AzothLensLib.configSnapshot(config), _pool(poolId));
    }

    /// @notice Returns all global config parameters as a snapshot
    function globalConfig() external view returns (AzothLensLib.ConfigSnapshot memory) {
        return AzothLensLib.configSnapshot(config);
    }

    /// @notice Returns the raw pool entry from config
    function poolEntry(bytes32 poolId) external view returns (IAzothConfig.PoolEntry memory) {
        return _pool(poolId);
    }

    /// @notice Returns all registered pool IDs
    function allPoolIds() external view returns (bytes32[] memory) {
        return config.getAllPoolIds();
    }

    /// @notice Returns the number of registered pools
    function poolCount() external view returns (uint256) {
        return config.getPoolCount();
    }

    /// @notice Returns whether a pool is currently active
    function isPoolLive(bytes32 poolId) external view returns (bool) {
        return config.isPoolLive(poolId);
    }

    // ═══════════════════════════════════════════════════════════════
    //  ALM / ENGINE
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns a full ALM engine snapshot for a pool
    function almSnapshot(bytes32 poolId) external view returns (AzothLensLib.ALMSnapshot memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.almSnapshot(_ev(p), _alm(p));
    }

    /// @notice Returns a user's ALM token balance for a pool
    function almBalanceOf(bytes32 poolId, address user) external view returns (uint256) {
        return IERC20(_pool(poolId).engine).balanceOf(user);
    }

    /// @notice Returns the total ALM token supply for a pool
    function almTotalSupply(bytes32 poolId) external view returns (uint256) {
        return IERC20(_pool(poolId).engine).totalSupply();
    }

    /// @notice Returns the ALM's total token holdings (excluding fees)
    function almTotalHoldings(bytes32 poolId) external view returns (uint256 totalA, uint256 totalB) {
        return _alm(_pool(poolId)).totalHoldings();
    }

    /// @notice Returns the ALM's total token holdings including pending fees
    function almTotalHoldingsWithFees(bytes32 poolId) external view returns (uint256 totalA, uint256 totalB) {
        return _alm(_pool(poolId)).totalHoldingsWithFees();
    }

    /// @notice Returns the ALM token price in USD (WAD)
    function almTokenPriceUSD(bytes32 poolId) external view returns (uint256) {
        return _ev(_pool(poolId)).tokenPriceUSD();
    }

    /// @notice Returns the ALM token price denominated in the volatile token
    function almPriceInA(bytes32 poolId) external view returns (uint256) {
        return _ev(_pool(poolId)).tokenPriceInA();
    }

    /// @notice Returns the ALM token price denominated in the stable token
    function almPriceInB(bytes32 poolId) external view returns (uint256) {
        return _ev(_pool(poolId)).tokenPriceInB();
    }

    /// @notice Returns the ALM engine's total value locked in USD
    function almTVL(bytes32 poolId) external view returns (uint256) {
        return _ev(_pool(poolId)).totalValueUSD();
    }

    /// @notice Returns the active wide, base, and limit tick ranges for a pool's ALM
    function almActiveRanges(bytes32 poolId) external view returns (int24 wL, int24 wU, int24 bL, int24 bU, int24 lL, int24 lU) {
        return _ev(_pool(poolId)).activeRanges();
    }

    /// @notice Returns the liquidity amounts in each of the three ALM ranges
    function almRangeLiquidities(bytes32 poolId) external view returns (uint128 wide, uint128 base, uint128 limit) {
        return _ev(_pool(poolId)).rangeLiquidities();
    }

    /// @notice Returns token holdings for a specific tick range in the ALM
    function almRangeHoldings(bytes32 poolId, int24 lower, int24 upper) external view returns (uint256 a, uint256 b) {
        return _ev(_pool(poolId)).rangeHoldings(lower, upper, false);
    }

    /// @notice Returns idle (undeployed) token balances sitting in the ALM
    function almIdleBalances(bytes32 poolId) external view returns (uint256 idleA, uint256 idleB) {
        IEngineViewer ev = _ev(_pool(poolId));
        return (ev.idleBalanceA(), ev.idleBalanceB());
    }

    /// @notice Returns gross uncollected fees from Uniswap positions
    function almGrossPendingFees(bytes32 poolId) external view returns (uint128 feeA, uint128 feeB) {
        return _ev(_pool(poolId)).grossPendingFees();
    }

    /// @notice Returns the CDP's share of pending fees
    function almCdpPendingFees(bytes32 poolId) external view returns (uint128 feeA, uint128 feeB) {
        return _ev(_pool(poolId)).cdpPendingFees();
    }

    /// @notice Returns the treasury's share of pending fees
    function almTreasuryPendingFees(bytes32 poolId) external view returns (uint128 feeA, uint128 feeB) {
        return _ev(_pool(poolId)).treasuryPendingFees();
    }

    /// @notice Returns the vault's share of pending fees
    function almVaultPendingFees(bytes32 poolId) external view returns (uint128 feeA, uint128 feeB) {
        return _ev(_pool(poolId)).vaultPendingFees();
    }

    /// @notice Returns fees already accrued and owed to the CDP
    function almCdpOwedFees(bytes32 poolId) external view returns (uint128 owedA, uint128 owedB) {
        return _ev(_pool(poolId)).cdpOwedFees();
    }

    /// @notice Returns fees already accrued and owed to the treasury
    function almTreasuryOwedFees(bytes32 poolId) external view returns (uint128 owedA, uint128 owedB) {
        return _ev(_pool(poolId)).treasuryOwedFees();
    }

    /// @notice Returns the ALM's current anchor tick
    function almAnchorTick(bytes32 poolId) external view returns (int24) {
        return _ev(_pool(poolId)).anchorTick();
    }

    /// @notice Returns the timestamp of the last ALM rebalance
    function almLastRebalance(bytes32 poolId) external view returns (uint48) {
        return _ev(_pool(poolId)).lastRebalanceTimestamp();
    }

    /// @notice Returns seconds remaining in the rebalance cooldown
    function almCooldownRemaining(bytes32 poolId) external view returns (uint256) {
        return _ev(_pool(poolId)).cooldownRemaining();
    }

    /// @notice Checks if the ALM is ready for rebalance, returns readiness and reason
    function almIsRebalanceReady(bytes32 poolId) external view returns (bool ready, string memory reason) {
        return _ev(_pool(poolId)).isRebalanceReady();
    }

    /// @notice Previews how many ALM tokens will be minted for given token amounts
    function almPreviewDeposit(bytes32 poolId, uint256 maxA, uint256 maxB) external view returns (uint256 willMint, uint256 willUseA, uint256 willUseB) {
        return _ev(_pool(poolId)).previewDeposit(maxA, maxB);
    }

    /// @notice Previews token amounts returned for burning ALM tokens
    function almPreviewWithdraw(bytes32 poolId, uint256 burnAmount) external view returns (uint256 willGetA, uint256 willGetB) {
        return _ev(_pool(poolId)).previewWithdraw(burnAmount);
    }

    /// @notice Returns the current stable-per-volatile deposit ratio for the ALM
    function almDepositRatio(bytes32 poolId) external view returns (uint256 bPerA) {
        return _ev(_pool(poolId)).depositRatio();
    }

    // ═══════════════════════════════════════════════════════════════
    //  CDP / LENDING
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns a full CDP lending snapshot for a pool
    function cdpSnapshot(bytes32 poolId) external view returns (AzothLensLib.CDPSnapshot memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.cdpSnapshot(_lv(p), _cdp(p));
    }

    /// @notice Returns a user's CDP share balance for a pool
    function cdpBalanceOf(bytes32 poolId, address user) external view returns (uint256) {
        return IERC20(_pool(poolId).lending).balanceOf(user);
    }

    /// @notice Returns the total CDP share supply for a pool
    function cdpTotalSupply(bytes32 poolId) external view returns (uint256) {
        return IERC20(_pool(poolId).lending).totalSupply();
    }

    /// @notice Returns the total stable assets held by the CDP
    function cdpTotalAssets(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).totalAssets();
    }

    /// @notice Returns the CDP share price
    function cdpSharePrice(bytes32 poolId) external view returns (uint256) {
        return _lv(_pool(poolId)).sharePrice();
    }

    /// @notice Returns total stable deposited by suppliers
    function cdpPoolDeposits(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).poolDeposits();
    }

    /// @notice Returns total stable currently borrowed from the CDP
    function cdpPoolBorrowed(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).poolBorrowed();
    }

    /// @notice Returns stable available to borrow from the CDP
    function cdpPoolAvailable(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).poolAvailable();
    }

    /// @notice Returns total fees earned by the CDP
    function cdpEarnedFees(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).earnedFeesStable();
    }

    /// @notice Returns total ALM collateral locked in the CDP
    function cdpTotalCollateral(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).totalCollateralALM();
    }

    /// @notice Returns total stable owed across all borrowers
    function cdpTotalOwed(bytes32 poolId) external view returns (uint256) {
        return _cdp(_pool(poolId)).totalOwedStable();
    }

    /// @notice Returns the CDP utilization rate in bps
    function cdpUtilizationBps(bytes32 poolId) external view returns (uint256) {
        return _lv(_pool(poolId)).utilizationBps();
    }

    /// @notice Returns the amount of stable available to borrow (respecting utilization cap)
    function cdpAvailableToBorrow(bytes32 poolId) external view returns (uint256) {
        return _lv(_pool(poolId)).availableToBorrow();
    }

    /// @notice Returns the total collateral value in USD for a pool's CDP
    function cdpTotalCollateralValueUSD(bytes32 poolId) external view returns (uint256) {
        return _lv(_pool(poolId)).totalCollateralValueUSD();
    }

    /// @notice Returns cumulative fees earned by the CDP since inception
    function cdpCumulativeFees(bytes32 poolId) external view returns (uint256) {
        return _lv(_pool(poolId)).cumulativeFeesEarned();
    }

    /// @notice Previews stable returned for redeeming CDP shares
    function cdpPreviewRedeem(bytes32 poolId, uint256 shares) external view returns (uint256) {
        return _lv(_pool(poolId)).previewRedeem(shares);
    }

    /// @notice Previews CDP shares minted for supplying stable
    function cdpPreviewSupply(bytes32 poolId, uint256 usdc) external view returns (uint256) {
        return _lv(_pool(poolId)).previewSupply(usdc);
    }

    /// @notice Returns a borrower's debt position details (collateral, debt, CR, HF, liquidatable)
    function cdpDebtPosition(bytes32 poolId, address user)
        external
        view
        returns (uint256 collateralALM, uint256 collateralValueUSD, uint256 owedStable, uint256 owedValueUSD, uint256 crBps, uint256 hf, bool liquidatable)
    {
        return _lv(_pool(poolId)).debtPosition(user);
    }

    /// @notice Returns an extended debt view including liquidation price and equity
    function cdpDebtView(bytes32 poolId, address user) external view returns (AzothLensLib.DebtView memory) {
        return AzothLensLib.debtView(user, _lv(_pool(poolId)));
    }

    /// @notice Returns the volatile price at which a user's position becomes liquidatable
    function cdpLiquidationTriggerPrice(bytes32 poolId, address user) external view returns (uint256) {
        return _lv(_pool(poolId)).liquidationTriggerPrice(user);
    }

    /// @notice Returns the max stable repayable in a single liquidation for a user
    function cdpMaxRepayable(bytes32 poolId, address user) external view returns (uint256) {
        return _lv(_pool(poolId)).maxRepayableForLiquidation(user);
    }

    /// @notice Returns a borrower's net equity in USD
    function cdpBorrowerEquityUSD(bytes32 poolId, address user) external view returns (uint256) {
        return _lv(_pool(poolId)).borrowerEquityUSD(user);
    }

    /// @notice Returns a borrower's net equity denominated in the volatile token
    function cdpBorrowerEquityVolatile(bytes32 poolId, address user) external view returns (uint256) {
        return _lv(_pool(poolId)).borrowerEquityInVolatile(user);
    }

    // ═══════════════════════════════════════════════════════════════
    //  VAULT
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns a full vault snapshot for a pool
    function vaultSnapshot(bytes32 poolId) external view returns (AzothLensLib.VaultSnapshot memory) {
        return AzothLensLib.vaultSnapshot(_vault(_pool(poolId)));
    }

    /// @notice Returns a user's vault share balance
    function vaultBalanceOf(bytes32 poolId, address user) external view returns (uint256) {
        return IERC20(_pool(poolId).vault).balanceOf(user);
    }

    /// @notice Returns the total vault share supply
    function vaultTotalSupply(bytes32 poolId) external view returns (uint256) {
        return IERC20(_pool(poolId).vault).totalSupply();
    }

    /// @notice Returns the vault's total net assets in volatile-token terms
    function vaultTotalAssets(bytes32 poolId) external view returns (uint256) {
        return _vault(_pool(poolId)).totalAssets();
    }

    /// @notice Returns the vault share price in WAD
    function vaultSharePrice(bytes32 poolId) external view returns (uint256) {
        return _vault(_pool(poolId)).sharePrice();
    }

    /// @notice Returns total ALM collateral locked by the vault
    function vaultTotalCollateral(bytes32 poolId) external view returns (uint256) {
        return _vault(_pool(poolId)).totalCollateralALM();
    }

    /// @notice Returns the vault's total stable debt
    function vaultTotalDebt(bytes32 poolId) external view returns (uint256) {
        return _vault(_pool(poolId)).totalDebtStable();
    }

    /// @notice Returns the vault's health factor
    function vaultHealthFactor(bytes32 poolId) external view returns (uint256) {
        return _vault(_pool(poolId)).healthFactor();
    }

    /// @notice Previews vault shares minted for a volatile deposit
    function vaultPreviewDeposit(bytes32 poolId, uint256 volatileAmount) external view returns (uint256) {
        return _vault(_pool(poolId)).previewDeposit(volatileAmount);
    }

    /// @notice Previews volatile returned for burning vault shares
    function vaultPreviewWithdraw(bytes32 poolId, uint256 shares) external view returns (uint256) {
        return _vault(_pool(poolId)).previewWithdraw(shares);
    }

    // ═══════════════════════════════════════════════════════════════
    //  HUB / USER POSITIONS
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns raw stake data (deposited volatile, vault shares, timestamp) for a user
    function hubStake(address user, bytes32 poolId) external view returns (uint256 depositedVolatile, uint256 vaultShares, uint48 openedAt) {
        return IAzothHub(config.hub()).stakes(user, poolId);
    }

    /// @notice Returns whether a user has an open position in a pool
    function hubHasPosition(address user, bytes32 poolId) external view returns (bool) {
        return hubViewer.hasPosition(user, poolId);
    }

    /// @notice Returns enriched stake details (equity, PnL, health factor) for a user
    function hubStakeDetails(address user, bytes32 poolId) external view returns (IHubViewer.StakeView memory) {
        return hubViewer.stakeDetails(user, poolId);
    }

    /// @notice Returns enriched stake details for all of a user's positions
    function hubAllStakes(address user) external view returns (IHubViewer.StakeView[] memory) {
        return hubViewer.allStakes(user);
    }

    /// @notice Previews the result of opening a new position
    function hubPreviewOpen(bytes32 poolId, uint256 volatileAmount) external view returns (IHubViewer.OpenPreview memory) {
        return hubViewer.previewOpen(poolId, volatileAmount);
    }

    /// @notice Previews the result of closing a user's position
    function hubPreviewClose(address user, bytes32 poolId) external view returns (IHubViewer.ClosePreview memory) {
        return hubViewer.previewClose(user, poolId);
    }

    /// @notice Returns total volatile deposited in a pool across all users
    function hubPoolVolatileDeposited(bytes32 poolId) external view returns (uint256) {
        return hubViewer.poolVolatileDeposited(poolId);
    }

    /// @notice Returns the number of active users in a pool
    function hubPoolActiveUsers(bytes32 poolId) external view returns (uint256) {
        return hubViewer.poolActiveUsers(poolId);
    }

    // ═══════════════════════════════════════════════════════════════
    //  USER BALANCES (all 3 share types in one call)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns a user's ALM, CDP, and vault balances for a pool in one call
    function userBalances(address user, bytes32 poolId) external view returns (AzothLensLib.UserBalances memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        return AzothLensLib.userBalances(user, _alm(p), _cdp(p), _vault(p), _ev(p), _lv(p), p);
    }

    // ═══════════════════════════════════════════════════════════════
    //  ORACLE / PRICE
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns the volatile token's USD price from Chainlink
    function volatilePrice(bytes32 poolId) external view override returns (uint256) {
        return PriceFetcher.readUSD(_pool(poolId).feedVolatile);
    }

    /// @notice Returns the stable token's USD price from Chainlink
    function stablePrice(bytes32 poolId) external view override returns (uint256) {
        return PriceFetcher.readUSD(_pool(poolId).feedStable);
    }

    /// @notice Returns the current spot tick from the Uniswap V3 pool
    function spotTick(bytes32 poolId) external view override returns (int24) {
        (, int24 tick,,,,,) = IUniswapV3Pool(_pool(poolId).uniPool).slot0();
        return tick;
    }

    /// @notice Returns the TWAP tick from the Uniswap V3 pool
    function twapTick(bytes32 poolId) external view override returns (int24) {
        uint32 window = config.twapWindowSeconds();
        if (window == 0) return int24(0);
        return PriceFetcher.twapTick(IUniswapV3Pool(_pool(poolId).uniPool), window);
    }

    /// @notice Returns the current sqrtPriceX96 from the Uniswap V3 pool
    function spotSqrtPriceX96(bytes32 poolId) external view returns (uint160) {
        (uint160 sqrtP,,,,,,) = IUniswapV3Pool(_pool(poolId).uniPool).slot0();
        return sqrtP;
    }

    // ═══════════════════════════════════════════════════════════════
    //  POOL CARDS (existing)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Builds a detailed pool card with ALM, CDP, vault, and APY data
    function poolCard(bytes32 poolId) public view override returns (PoolCard memory card) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IEngineViewer ev = _ev(p);
        IAzothCDP cdp = _cdp(p);

        card.poolId = poolId;
        card.volatile = p.volatile;
        card.stable = p.stable;
        card.volatileSymbol = IERC20Metadata(p.volatile).symbol();
        card.stableSymbol = IERC20Metadata(p.stable).symbol();
        card.decimalsVolatile = p.decimalsVolatile;
        card.decimalsStable = p.decimalsStable;
        card.feeTier = uint24(IUniswapV3Pool(p.uniPool).fee());
        card.engineTVL_USD = ev.totalValueUSD();
        card.almSupply = ev.totalMinted();
        card.almPriceUSD = ev.tokenPriceUSD();
        card.currentTick = ev.currentTick();
        (card.wideRange[0], card.wideRange[1], card.baseRange[0], card.baseRange[1], card.limitRange[0], card.limitRange[1]) = ev.activeRanges();
        (card.wideLiquidity, card.baseLiquidity, card.limitLiquidity) = ev.rangeLiquidities();
        uint256 deposits = cdp.poolDeposits();
        card.cdpTotalSupplied = deposits;
        card.cdpAvailable = cdp.poolAvailable();
        card.cdpUtilBps = deposits > 0 ? cdp.poolBorrowed() * 10000 / deposits : 0;
        uint256 supply = IERC20(address(cdp)).totalSupply();
        uint256 stableUnit = 10 ** p.decimalsStable;
        card.cdpSharePrice = supply > 0 ? cdp.totalAssets() * stableUnit / supply : stableUnit;
        card.cdpFeesEarned = cdp.earnedFeesStable();
        card.totalDepositsVolatile = hubViewer.poolVolatileDeposited(poolId);
        card.activeUsers = hubViewer.poolActiveUsers(poolId);
        card.live = p.live;

        if (p.vault != address(0)) {
            IAzothVault vault = _vault(p);
            card.vaultSharePrice = vault.sharePrice();
            card.vaultTotalShares = IERC20(p.vault).totalSupply();
            card.vaultTotalCollateralALM = vault.totalCollateralALM();
            card.vaultTotalDebtStable = vault.totalDebtStable();
            card.vaultHealthFactor = vault.healthFactor();
        }

        (card.estimatedLpApyBps, card.estimatedSupplyApyBps) =
            _estimateApys(ev, p.feedVolatile, p.feedStable, p.decimalsVolatile, p.decimalsStable, card.engineTVL_USD, card.cdpTotalSupplied);
    }

    /// @notice Returns pool cards for every registered pool
    function allPoolCards() external view override returns (PoolCard[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        PoolCard[] memory cards = new PoolCard[](len);
        for (uint256 i; i < len;) {
            cards[i] = poolCard(pools[i]);
            unchecked {
                ++i;
            }
        }
        return cards;
    }

    // ═══════════════════════════════════════════════════════════════
    //  USER PORTFOLIO (existing)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns portfolio entries for all pools where the user has a position
    function userPortfolio(address user) external view override returns (PortfolioEntry[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            if (hubViewer.hasPosition(user, pools[i])) count++;
            unchecked {
                ++i;
            }
        }
        PortfolioEntry[] memory entries = new PortfolioEntry[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            if (hubViewer.hasPosition(user, pools[i])) {
                entries[idx] = this.userPortfolioEntry(user, pools[i]);
                idx++;
            }
            unchecked {
                ++i;
            }
        }
        return entries;
    }

    /// @notice Returns a single portfolio entry with PnL, equity, and health for a user/pool pair
    function userPortfolioEntry(address user, bytes32 poolId) external view override returns (PortfolioEntry memory entry) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        entry.poolId = poolId;
        entry.pairLabel = string.concat(IERC20Metadata(p.volatile).symbol(), "/", IERC20Metadata(p.stable).symbol());
        entry.depositedVolatile = sv.depositedVolatile;
        entry.vaultShares = sv.vaultShares;
        entry.almValueUSD = sv.almValueUSD;
        entry.debtValueUSD = sv.debtValueUSD;
        entry.currentEquityUSD = sv.equityUSD;
        entry.currentEquityVolatile = sv.equityInVolatile;
        entry.collateralRatioBps = sv.collateralRatioBps;
        entry.healthFactor = sv.healthFactor;
        entry.liquidatable = sv.liquidatable;
        entry.liquidationPriceUSD = sv.liquidationPrice;
        entry.pnlUSD = sv.pnlUSD;
        if (sv.depositedVolatile > 0) {
            uint256 depValueUSD = TokenMath.toUSD(sv.depositedVolatile, sv.currentVolatilePrice, p.decimalsVolatile);
            entry.pnlPercent = depValueUSD > 0 ? sv.pnlUSD * 10000 / int256(depValueUSD) : int256(0);
        }
    }

    // ═══════════════════════════════════════════════════════════════
    //  SUPPLIER POSITIONS (existing)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Returns CDP supplier positions across all pools where the user holds shares
    function supplierPositions(address user) external view override returns (SupplierView[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 len = pools.length;
        uint256 count;
        for (uint256 i; i < len;) {
            if (IERC20(config.getPool(pools[i]).lending).balanceOf(user) > 0) count++;
            unchecked {
                ++i;
            }
        }
        SupplierView[] memory views = new SupplierView[](count);
        uint256 idx;
        for (uint256 i; i < len;) {
            IAzothConfig.PoolEntry memory p = _pool(pools[i]);
            uint256 shares = IERC20(p.lending).balanceOf(user);
            if (shares > 0) {
                IAzothCDP cdp = _cdp(p);
                uint256 cdpSupply = IERC20(p.lending).totalSupply();
                uint256 redeemable = cdpSupply > 0 ? shares * cdp.totalAssets() / cdpSupply : 0;
                uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
                views[idx] = SupplierView({
                    poolId: pools[i],
                    pairLabel: string.concat(IERC20Metadata(p.volatile).symbol(), "/", IERC20Metadata(p.stable).symbol()),
                    sharesHeld: shares,
                    shareValueUSD: TokenMath.toUSD(redeemable, stabPrice, p.decimalsStable),
                    redeemableUSDC: redeemable,
                    apyBps: 0
                });
                idx++;
            }
            unchecked {
                ++i;
            }
        }
        return views;
    }

    // ═══════════════════════════════════════════════════════════════
    //  ESTIMATORS (existing)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Estimates borrow, ALM minted, collateral ratio, and liquidation price for a new position
    function estimateOpen(bytes32 poolId, uint256 volatileAmount)
        external
        view
        override
        returns (uint256 borrow, uint256 estALM, uint256 crBps, uint256 liqPrice)
    {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IAzothVault vault = _vault(p);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        borrow = TokenMath.fromUSD(TokenMath.toUSD(volatileAmount, volPrice, p.decimalsVolatile), stabPrice, p.decimalsStable);
        estALM = vault.previewDeposit(volatileAmount);
        crBps = 20000;
        liqPrice = volPrice * uint256(config.liquidationThresholdBps()) / 20000;
    }

    /// @notice Estimates volatile returned, debt repaid, and PnL for closing a position
    function estimateClose(address user, bytes32 poolId) external view override returns (uint256 estVolatile, uint256 debtRepay, int256 estPnl) {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        if (sv.vaultShares == 0) return (0, 0, 0);
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IAzothVault vault = _vault(p);
        estVolatile = vault.previewWithdraw(sv.vaultShares);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        debtRepay = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 valueBack = TokenMath.toUSD(estVolatile, volPrice, p.decimalsVolatile);
        uint256 depValue = TokenMath.toUSD(sv.depositedVolatile, volPrice, p.decimalsVolatile);
        estPnl = int256(valueBack) - int256(depValue);
    }

    /// @notice Estimates the result of topping up a position (new ALM, CR, liquidation price)
    function estimateTopUp(address user, bytes32 poolId, uint256 amtA, uint256 amtB)
        external
        view
        override
        returns (uint256 estALM, uint256 newCR, uint256 newLiqPrice)
    {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IEngineViewer ev = _ev(p);
        (estALM,,) = ev.previewDeposit(amtA, amtB);
        uint256 newAlm = sv.vaultShares + estALM;
        uint256 almPriceUSD = ev.tokenPriceUSD();
        uint256 almValueUSD = newAlm * almPriceUSD / 1e18;
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        IAzothVault vault = _vault(p);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 debt = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        uint256 debtUSD = TokenMath.toUSD(debt, stabPrice, p.decimalsStable);
        newCR = debtUSD > 0 ? almValueUSD * 10000 / debtUSD : type(uint256).max;
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        newLiqPrice = volPrice * uint256(config.liquidationThresholdBps()) * debtUSD / (almValueUSD * 10000);
    }

    /// @notice Estimates the result of paying down debt (new debt, CR, liquidation price)
    function estimatePayDown(address user, bytes32 poolId, uint256 stableAmt)
        external
        view
        override
        returns (uint256 newDebt, uint256 newCR, uint256 newLiqPrice)
    {
        IHubViewer.StakeView memory sv = hubViewer.stakeDetails(user, poolId);
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IAzothVault vault = _vault(p);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 currentDebt = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        newDebt = currentDebt > stableAmt ? currentDebt - stableAmt : 0;
        IEngineViewer ev = _ev(p);
        uint256 almPriceUSD = ev.tokenPriceUSD();
        uint256 almValueUSD = sv.vaultShares * almPriceUSD / 1e18;
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);
        uint256 debtUSD = TokenMath.toUSD(newDebt, stabPrice, p.decimalsStable);
        newCR = debtUSD > 0 ? almValueUSD * 10000 / debtUSD : type(uint256).max;
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        newLiqPrice = debtUSD > 0 && almValueUSD > 0 ? volPrice * uint256(config.liquidationThresholdBps()) * debtUSD / (almValueUSD * 10000) : 0;
    }

    // ═══════════════════════════════════════════════════════════════
    //  LIQUIDATION SCANNER (existing)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Scans users across all pools and returns positions eligible for liquidation
    function scanLiquidatable(address[] calldata users) external view override returns (LiquidatablePosition[] memory) {
        bytes32[] memory pools = config.getAllPoolIds();
        uint256 usersLen = users.length;
        uint256 poolsLen = pools.length;

        uint256 count;
        for (uint256 i; i < usersLen;) {
            for (uint256 j; j < poolsLen;) {
                if (hubViewer.hasPosition(users[i], pools[j])) {
                    IHubViewer.StakeView memory sv = hubViewer.stakeDetails(users[i], pools[j]);
                    if (sv.liquidatable) count++;
                }
                unchecked {
                    ++j;
                }
            }
            unchecked {
                ++i;
            }
        }
        LiquidatablePosition[] memory results = new LiquidatablePosition[](count);
        uint256 idx;
        for (uint256 i; i < usersLen;) {
            for (uint256 j; j < poolsLen;) {
                if (hubViewer.hasPosition(users[i], pools[j])) {
                    IHubViewer.StakeView memory sv = hubViewer.stakeDetails(users[i], pools[j]);
                    if (sv.liquidatable) {
                        results[idx++] = _buildLiqPos(users[i], pools[j], sv);
                    }
                }
                unchecked {
                    ++j;
                }
            }
            unchecked {
                ++i;
            }
        }
        return results;
    }

    /// @notice Builds a LiquidatablePosition struct from a user's stake view
    function _buildLiqPos(address user, bytes32 poolId, IHubViewer.StakeView memory sv) internal view returns (LiquidatablePosition memory) {
        IAzothConfig.PoolEntry memory p = _pool(poolId);
        IAzothVault vault = _vault(p);
        uint256 totalSupply = IERC20(p.vault).totalSupply();
        uint256 debt = totalSupply > 0 ? vault.totalDebtStable() * sv.vaultShares / totalSupply : 0;
        uint16 maxCloseBps = config.maxLiquidationCloseBps();
        uint16 bonusBps = config.liquidationBonusBps();
        return LiquidatablePosition({
            user: user,
            poolId: poolId,
            debt: debt,
            collateralValueUSD: sv.almValueUSD,
            healthFactor: sv.healthFactor,
            maxRepay: debt * uint256(maxCloseBps) / 10000,
            estimatedBonus: debt * uint256(maxCloseBps) * uint256(bonusBps) / (10000 * 10000)
        });
    }

    // ═══════════════════════════════════════════════════════════════
    //  APY HELPERS (internal)
    // ═══════════════════════════════════════════════════════════════

    /// @notice Computes total pending + owed fees in USD across all fee buckets
    function _pendingFeesUSD(IEngineViewer ev, address feedVol, address feedStab, uint8 decVol, uint8 decStab) internal view returns (uint256 result) {
        uint256 fA;
        uint256 fB;
        {
            (uint128 pA, uint128 pB) = ev.grossPendingFees();
            (uint128 cA, uint128 cB) = ev.cdpOwedFees();
            (uint128 tA, uint128 tB) = ev.treasuryOwedFees();
            fA = uint256(pA) + uint256(cA) + uint256(tA);
            fB = uint256(pB) + uint256(cB) + uint256(tB);
        }
        result = TokenMath.toUSD(fA, PriceFetcher.readUSD(feedVol), decVol) + TokenMath.toUSD(fB, PriceFetcher.readUSD(feedStab), decStab);
    }

    /// @notice Estimates annualized LP and supply APYs from pending fees since last rebalance
    function _estimateApys(IEngineViewer ev, address feedVol, address feedStab, uint8 decVol, uint8 decStab, uint256 tvlUSD, uint256 cdpSupplied)
        internal
        view
        returns (uint256 lpApy, uint256 supplyApy)
    {
        uint256 feesUSD = _pendingFeesUSD(ev, feedVol, feedStab, decVol, decStab);
        if (tvlUSD == 0 || feesUSD == 0) return (0, 0);

        uint48 lr = ev.lastRebalanceTimestamp();
        uint256 elapsed = lr > 0 ? block.timestamp - uint256(lr) : 1 hours;
        if (elapsed == 0) elapsed = 1;

        uint256 annual = feesUSD * 365 days / elapsed;
        uint256 cdpBps = uint256(config.cdpFeeShareBps());
        lpApy = annual * (10000 - cdpBps - uint256(config.protocolFeeShareBps())) / tvlUSD;

        if (cdpSupplied > 0) {
            uint256 sp = PriceFetcher.readUSD(feedStab);
            uint256 cdpUSD = TokenMath.toUSD(cdpSupplied, sp, decStab);
            if (cdpUSD > 0) supplyApy = annual * cdpBps / cdpUSD;
        }
    }
}
