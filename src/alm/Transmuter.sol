// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { ERC20Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IUniswapV3MintCallback } from "@uniswap/v3-core/contracts/interfaces/callback/IUniswapV3MintCallback.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { PositionKey } from "@uniswap/v3-periphery/contracts/libraries/PositionKey.sol";
import { ITransmuter } from "../interfaces/ITransmuter.sol";
import { IArcanum } from "../interfaces/IArcanum.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";
import { TransmuterLib } from "./TransmuterLib.sol";

/// @title Transmuter — Automated Liquidity Manager
/// @notice Manages a three-tier Uniswap V3 liquidity strategy (Wide + Base + Limit) via
///         direct pool calls (no NonfungiblePositionManager). On every deposit, withdrawal,
///         or rebalance the full liquidity is removed and re-deployed at the current tick,
///         compounding 90% of accumulated fees and forwarding 10% to the CDP pool.
///
/// @dev    ERC-20 LP token (not ERC-4626 — deposits are two-sided).
///         Uses EIP-7201 namespaced storage for upgrade safety.
///         Pure math is delegated to TransmuterLib.
contract Transmuter is ITransmuter, ERC20Upgradeable, PausableUpgradeable, ReentrancyGuardTransient, UUPSUpgradeable, IUniswapV3MintCallback {
    using SafeERC20 for IERC20;

    uint24 constant HUNDRED_PERCENT = 1e6;
    uint24 constant MINIMUM_LIQUIDITY = 1e3;

    // ─── EIP-7201 namespaced storage ─────────────────────────────────────────
    // keccak256(abi.encode(uint256(keccak256("azoth.alm.storage")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE_SLOT = 0x62981834421c3a3dfe6a0281dda71f31d8bc971d2cb592ed9740084d9d675700;

    /// @dev Returns a pointer to the EIP-7201 namespaced storage struct.
    function _getStorage() internal pure returns (ALMStorage storage s) {
        bytes32 slot = STORAGE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the ALM.
    /// @param _pool               Uniswap V3 pool (e.g. WETH/USDC 0.05%).
    /// @param _owner              Contract owner; can update config and upgrade.
    /// @param _keeper             Keeper address allowed to trigger rebalances.
    /// @param _baseLowerThreshold Downside width (in ticks) of the base position.
    /// @param _baseUpperThreshold Upside width (in ticks) of the base position.
    /// @param _wideLowerThreshold Downside width (in ticks) of the wide position.
    /// @param _wideUpperThreshold Upside width (in ticks) of the wide position.
    /// @param _limitLowerThreshold Downside width (in ticks) of the limit order (bid).
    /// @param _limitUpperThreshold Upside width (in ticks) of the limit order (ask).
    /// @param _wideRangeWeight    Fraction of liquidity allocated to the wide range (out of 1e6).
    /// @param _cdpFeeShare        Fraction of fees forwarded to CDP suppliers (out of 1e6, e.g. 100_000 = 10%).
    /// @param _period             Minimum seconds between passive rebalances.
    /// @param _maxTwapDeviation   Maximum tick deviation from TWAP before rebalance reverts.
    /// @param _twapDuration       TWAP lookback in seconds.
    /// @param _maxTotalSupply     Hard cap on LP token supply (use type(uint256).max for no cap).
    function initialize(
        address _pool,
        address _owner,
        address _keeper,
        int24 _baseLowerThreshold,
        int24 _baseUpperThreshold,
        int24 _wideLowerThreshold,
        int24 _wideUpperThreshold,
        int24 _limitLowerThreshold,
        int24 _limitUpperThreshold,
        uint24 _wideRangeWeight,
        uint24 _cdpFeeShare,
        uint32 _period,
        int24 _maxTwapDeviation,
        uint32 _twapDuration,
        uint256 _maxTotalSupply
    ) external initializer {
        __ERC20_init("Azoth ALM LP", "azALM");

        ALMStorage storage $ = _getStorage();
        $.pool = IUniswapV3Pool(_pool);
        $.token0 = IERC20($.pool.token0());
        $.token1 = IERC20($.pool.token1());
        $.tickSpacing = $.pool.tickSpacing();
        $.maxTick = (TickMath.MAX_TICK / $.tickSpacing) * $.tickSpacing;
        $.owner = _owner;
        $.keeper = _keeper;
        $.baseLowerThreshold = _baseLowerThreshold;
        $.baseUpperThreshold = _baseUpperThreshold;
        $.wideLowerThreshold = _wideLowerThreshold;
        $.wideUpperThreshold = _wideUpperThreshold;
        $.limitLowerThreshold = _limitLowerThreshold;
        $.limitUpperThreshold = _limitUpperThreshold;
        $.wideRangeWeight = _wideRangeWeight;
        $.cdpFeeShare = _cdpFeeShare;
        $.period = _period;
        $.maxTwapDeviation = _maxTwapDeviation;
        $.twapDuration = _twapDuration;
        $.maxTotalSupply = _maxTotalSupply;
    }

    /// @dev Only the owner may authorize an upgrade.
    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
    }

    // ═══════════════════════════════════════════════════════════
    //                        MODIFIERS
    // ═══════════════════════════════════════════════════════════

    /// @dev Reverts if caller is not the registered vault.
    modifier onlyVault() {
        if (msg.sender != _getStorage().vault) revert AzothErrors.NotVault();
        _;
    }

    /// @dev Reverts if caller is neither the keeper nor the owner.
    modifier onlyKeeper() {
        ALMStorage storage $ = _getStorage();
        if (msg.sender != $.keeper && msg.sender != $.owner) revert AzothErrors.NotKeeper();
        _;
    }

    // ═══════════════════════════════════════════════════════════
    //                     DEPOSIT / WITHDRAW
    // ═══════════════════════════════════════════════════════════

    /// @notice Deposit token0 and token1 into the ALM and receive LP shares.
    ///         All existing liquidity is removed and re-deployed with the combined balance.
    /// @param amount0Desired  Maximum token0 willing to contribute.
    /// @param amount1Desired  Maximum token1 willing to contribute.
    /// @param amount0Min      Minimum token0 to contribute (slippage guard).
    /// @param amount1Min      Minimum token1 to contribute (slippage guard).
    /// @param to              Address to receive the LP shares.
    /// @return shares         LP shares minted.
    /// @return amount0        Actual token0 pulled from the caller.
    /// @return amount1        Actual token1 pulled from the caller.
    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 amount0Min, uint256 amount1Min, address to)
        external
        override
        nonReentrant
        onlyVault
        whenNotPaused
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        ALMStorage storage $ = _getStorage();
        TransmuterLib.checkTwap($.pool, $.twapDuration, $.maxTwapDeviation);
        if (to == address(0) || to == address(this)) revert AzothErrors.InvalidRecipient();
        if (amount0Desired == 0 && amount1Desired == 0) revert AzothErrors.ZeroDeposit();

        uint256 _totalSupply = totalSupply();
        (uint256 total0, uint256 total1) = _getTotalAmounts($);

        (shares, amount0, amount1) = TransmuterLib.calcSharesAndAmounts(_totalSupply, total0, total1, amount0Desired, amount1Desired);
        if (shares == 0) revert AzothErrors.ZeroShares();
        if (amount0 < amount0Min) revert AzothErrors.SlippageAmount0();
        if (amount1 < amount1Min) revert AzothErrors.SlippageAmount1();

        // Lock dead-address minimum liquidity on first deposit to prevent inflation attack
        if (_totalSupply == 0) {
            _mint(address(0xdead), MINIMUM_LIQUIDITY);
        }

        if (amount0 > 0) $.token0.safeTransferFrom(msg.sender, address(this), amount0);
        if (amount1 > 0) $.token1.safeTransferFrom(msg.sender, address(this), amount1);

        // Remove all liquidity (collecting + distributing fees), then re-place with new total
        if (_totalSupply > 0) {
            _withdrawAllLiquidity($);
        }
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);

        _mint(to, shares);
        if (totalSupply() > $.maxTotalSupply) revert AzothErrors.MaxSupplyExceeded();

        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Burn LP shares and receive a proportional amount of both tokens.
    ///         All liquidity is removed, the user's share is sent, and the remainder
    ///         is re-deployed.
    /// @param shares      LP shares to burn.
    /// @param amount0Min  Minimum token0 to receive (slippage guard).
    /// @param amount1Min  Minimum token1 to receive (slippage guard).
    /// @param to          Address to receive the tokens.
    /// @return amount0    Token0 returned to `to`.
    /// @return amount1    Token1 returned to `to`.
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external
        override
        nonReentrant
        onlyVault
        whenNotPaused
        returns (uint256 amount0, uint256 amount1)
    {
        ALMStorage storage $ = _getStorage();
        TransmuterLib.checkTwap($.pool, $.twapDuration, $.maxTwapDeviation);
        if (shares == 0) revert AzothErrors.ZeroShares();
        if (to == address(0) || to == address(this)) revert AzothErrors.InvalidRecipient();

        uint256 _totalSupply = totalSupply();
        _burn(msg.sender, shares);

        // Collapse all positions so we have idle balances to proportion from
        _withdrawAllLiquidity($);

        amount0 = (getBalance0() * shares) / _totalSupply;
        amount1 = (getBalance1() * shares) / _totalSupply;

        if (amount0 < amount0Min) revert AzothErrors.SlippageAmount0();
        if (amount1 < amount1Min) revert AzothErrors.SlippageAmount1();

        if (amount0 > 0) $.token0.safeTransfer(to, amount0);
        if (amount1 > 0) $.token1.safeTransfer(to, amount1);

        // Re-deploy remaining liquidity across all three positions
        if (totalSupply() > 0) {
            (, int24 tick,,,,,) = $.pool.slot0();
            _placePositions($, tick);
        }

        emit Withdraw(msg.sender, to, shares, amount0, amount1);
    }

    // ═══════════════════════════════════════════════════════════
    //                        REBALANCE
    // ═══════════════════════════════════════════════════════════

    /// @notice Passive rebalance: pull all liquidity → distribute fees → redeploy.
    ///         90% of collected fees are compounded back into liquidity; 10% go to CDP suppliers.
    ///         Enforces a minimum time between calls via `$.period`.
    function rebalance() external override nonReentrant onlyKeeper whenNotPaused {
        ALMStorage storage $ = _getStorage();
        if (block.timestamp < $.lastRebalanceTimestamp + $.period) revert AzothErrors.RebalanceTooSoon();
        TransmuterLib.checkTwap($.pool, $.twapDuration, $.maxTwapDeviation);
        _withdrawAllLiquidity($);
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);
        $.lastRebalanceTimestamp = uint40(block.timestamp);
        emit Rebalance(tick, getBalance0(), getBalance1(), totalSupply());
    }

    /// @notice Active rebalance: withdraw all liquidity, deploy wide + base while
    ///         routing the residual imbalance through an external aggregator, then
    ///         redeploy all three tiers cleanly with the now-balanced reserves.
    ///
    ///         Flow:
    ///         1. Collapse every active position (wide + base + limit).
    ///         2. Deploy wide + base; swap the leftover token imbalance externally.
    ///         3. Verify TWAP integrity after the swap.
    ///         4. Pull back wide + base (no limit was placed during step 2).
    ///         5. Redeploy all three tiers with the balanced token mix.
    ///
    /// @param swapParams  Keeper-computed params: direction, amount,
    ///                     swapper address, calldata, and minimum output.
    function activeRebalance(ExternalRebalanceParams memory swapParams) external override nonReentrant onlyKeeper whenNotPaused {
        ALMStorage storage $ = _getStorage();
        if (swapParams.swapper == address(0)) revert AzothErrors.ZeroSwapper();
        TransmuterLib.checkTwap($.pool, $.twapDuration, $.maxTwapDeviation);

        // ── Phase 1: Collapse all existing positions ──
        _withdrawAllLiquidity($);

        // ── Phase 2: Deploy wide + base, swap residual imbalance ──
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick, swapParams);

        // ── Phase 3: Validate price stability after the external swap ──
        TransmuterLib.checkTwap($.pool, $.twapDuration, $.maxTwapDeviation);

        // ── Phase 4: Pull back wide + base (no limit was placed during phase 2) ──
        _withdrawAllLiquidity($, false);

        // ── Phase 5: Redeploy all three tiers with balanced reserves ──
        (, tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);

        $.lastRebalanceTimestamp = uint40(block.timestamp);
        emit Rebalance(tick, getBalance0(), getBalance1(), totalSupply());
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Total token0 and token1 managed by this contract (idle + in all positions).
    function getTotalAmounts() public view override returns (uint256 total0, uint256 total1) {
        return _getTotalAmounts(_getStorage());
    }

    /// @notice Idle token0 held directly by this contract (not deployed in positions).
    function getBalance0() public view override returns (uint256) {
        return _getStorage().token0.balanceOf(address(this));
    }

    /// @notice Idle token1 held directly by this contract (not deployed in positions).
    function getBalance1() public view override returns (uint256) {
        return _getStorage().token1.balanceOf(address(this));
    }

    /// @notice Active tick ranges for all three positions: [wide, base, limit].
    ///         Each element is `[tickLower, tickUpper]`.
    function getPositions() public view override returns (int24[2][3] memory) {
        ALMStorage storage $ = _getStorage();
        return [[$.wideLower, $.wideUpper], [$.baseLower, $.baseUpper], [$.limitLower, $.limitUpper]];
    }

    /// @notice Returns the full ALM configuration for off-chain reads.
    function getConfig() external view override returns (ALMConfig memory config) {
        ALMStorage storage $ = _getStorage();
        config = ALMConfig({
            wideLowerThreshold: $.wideLowerThreshold,
            wideUpperThreshold: $.wideUpperThreshold,
            baseLowerThreshold: $.baseLowerThreshold,
            baseUpperThreshold: $.baseUpperThreshold,
            limitLowerThreshold: $.limitLowerThreshold,
            limitUpperThreshold: $.limitUpperThreshold,
            wideRangeWeight: $.wideRangeWeight,
            cdpFeeShare: $.cdpFeeShare,
            period: $.period,
            maxTwapDeviation: $.maxTwapDeviation,
            twapDuration: $.twapDuration,
            maxTotalSupply: $.maxTotalSupply,
            keeper: $.keeper,
            vault: $.vault,
            cdp: $.cdp,
            lastTick: $.lastTick,
            lastRebalanceTimestamp: $.lastRebalanceTimestamp
        });
    }

    /// @notice Cumulative fees collected in token0 since deployment.
    function totalFeesCollected0() external view returns (uint256) {
        return _getStorage().totalFeesCollected0;
    }

    /// @notice Cumulative fees collected in token1 since deployment.
    function totalFeesCollected1() external view returns (uint256) {
        return _getStorage().totalFeesCollected1;
    }

    /// @notice The underlying Uniswap V3 pool.
    function pool() external view override returns (IUniswapV3Pool) {
        return _getStorage().pool;
    }

    /// @notice Pool token0 address.
    function token0() external view override returns (address) {
        return address(_getStorage().token0);
    }

    /// @notice Pool token1 address.
    function token1() external view override returns (address) {
        return address(_getStorage().token1);
    }

    // ═══════════════════════════════════════════════════════════
    //                    UNISWAP V3 CALLBACK
    // ═══════════════════════════════════════════════════════════

    /// @notice Called by the Uniswap V3 pool during a `mint` operation.
    ///         Transfers the required token amounts from this contract to the pool.
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external override {
        ALMStorage storage $ = _getStorage();
        if (msg.sender != address($.pool)) revert AzothErrors.NotPool();
        if (amount0Owed > 0) $.token0.safeTransfer(msg.sender, amount0Owed);
        if (amount1Owed > 0) $.token1.safeTransfer(msg.sender, amount1Owed);
    }

    // ═══════════════════════════════════════════════════════════
    //                       ADMIN SETTERS
    // ═══════════════════════════════════════════════════════════

    /// @notice Set the Athanor that is authorized to deposit/withdraw.
    function setVault(address _vault) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().vault = _vault;
    }

    /// @notice Set the Arcanum that receives the CDP fee share.
    function setCDP(address _cdp) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().cdp = _cdp;
    }

    /// @notice Update the keeper address allowed to trigger rebalances.
    function setKeeper(address _keeper) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().keeper = _keeper;
    }

    /// @notice Transfer ownership to a new address (two-step: propose then accept).
    /// @param newOwner  Address that will become the pending owner.
    function transferOwnership(address newOwner) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        if (newOwner == address(0)) revert AzothErrors.ZeroAddress();
        _getStorage().pendingOwner = newOwner;
        emit OwnershipTransferStarted(_getStorage().owner, newOwner);
    }

    /// @notice Accept ownership after being proposed via `transferOwnership`.
    function acceptOwnership() external {
        ALMStorage storage $ = _getStorage();
        if (msg.sender != $.pendingOwner) revert AzothErrors.NotAuthorized();
        address previousOwner = $.owner;
        $.owner = msg.sender;
        $.pendingOwner = address(0);
        emit OwnershipTransferred(previousOwner, msg.sender);
    }

    /// @notice Update the fraction of fees forwarded to CDP suppliers (out of 1e6).
    /// @param _cdpFeeShare  New fee share (e.g. 100_000 = 10%). Must be ≤ 1e6.
    function setCdpFeeShare(uint24 _cdpFeeShare) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        if (_cdpFeeShare > HUNDRED_PERCENT) revert AzothErrors.FeeShareTooHigh();
        _getStorage().cdpFeeShare = _cdpFeeShare;
    }

    /// @notice Pause all deposits, withdrawals, and rebalances.
    function pause() external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _pause();
    }

    /// @notice Unpause the contract.
    function unpause() external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _unpause();
    }

    /// @notice Update TWAP and rebalance timing config.
    /// @param _period          Minimum seconds between passive rebalances.
    /// @param _maxTwapDeviation Maximum allowed spot-vs-TWAP tick deviation.
    /// @param _twapDuration    TWAP lookback window in seconds (e.g. 600 = 10 min).
    function setRebalanceConfig(uint32 _period, int24 _maxTwapDeviation, uint32 _twapDuration) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        ALMStorage storage $ = _getStorage();
        $.period = _period;
        $.maxTwapDeviation = _maxTwapDeviation;
        $.twapDuration = _twapDuration;
    }

    /// @notice Update the position tick thresholds that control range widths.
    function setPositionThresholds(
        int24 _baseLowerThreshold,
        int24 _baseUpperThreshold,
        int24 _wideLowerThreshold,
        int24 _wideUpperThreshold,
        int24 _limitLowerThreshold,
        int24 _limitUpperThreshold
    ) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        ALMStorage storage $ = _getStorage();
        $.baseLowerThreshold = _baseLowerThreshold;
        $.baseUpperThreshold = _baseUpperThreshold;
        $.wideLowerThreshold = _wideLowerThreshold;
        $.wideUpperThreshold = _wideUpperThreshold;
        $.limitLowerThreshold = _limitLowerThreshold;
        $.limitUpperThreshold = _limitUpperThreshold;
    }

    /// @notice Update the fraction of liquidity allocated to the wide range (out of 1e6).
    function setWideRangeWeight(uint24 _wideRangeWeight) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        if (_wideRangeWeight > HUNDRED_PERCENT) revert AzothErrors.FeeShareTooHigh();
        _getStorage().wideRangeWeight = _wideRangeWeight;
    }

    /// @notice Update the maximum LP token supply cap.
    function setMaxTotalSupply(uint256 _maxTotalSupply) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().maxTotalSupply = _maxTotalSupply;
    }

    /// @notice Add or remove a DEX aggregator address from the swapper whitelist.
    /// @param swapper  DEX aggregator router address.
    /// @param allowed  True to whitelist, false to remove.
    function setAllowedSwapper(address swapper, bool allowed) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        if (swapper == address(0)) revert AzothErrors.ZeroAddress();
        _getStorage().allowedSwappers[swapper] = allowed;
    }

    // ═══════════════════════════════════════════════════════════
    //                   INTERNAL — POOL READS
    // ═══════════════════════════════════════════════════════════

    /// @dev Sum of idle balances plus amounts backing each of the three active positions,
    ///      INCLUDING unclaimed trading fees accrued since the last rebalance.
    function _getTotalAmounts(ALMStorage storage $) internal view returns (uint256 total0, uint256 total1) {
        int24[2][3] memory positions = [[$.wideLower, $.wideUpper], [$.baseLower, $.baseUpper], [$.limitLower, $.limitUpper]];
        return TransmuterLib.computeTotalAmounts($.pool, address(this), $.token0, $.token1, positions, $.cdpFeeShare);
    }

    /// @dev Query the pool for the current state of one of our positions.
    function _readPosition(ALMStorage storage $, int24 tickLower, int24 tickUpper) internal view returns (uint128, uint256, uint256, uint128, uint128) {
        bytes32 key = PositionKey.compute(address(this), tickLower, tickUpper);
        return $.pool.positions(key);
    }

    // ═══════════════════════════════════════════════════════════
    //                INTERNAL — LIQUIDITY MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @dev Supply tokens to a Uniswap V3 range and return the actual amounts consumed.
    function _addLiquidity(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity) internal returns (uint256 amount0, uint256 amount1) {
        if (liquidity > 0) {
            (amount0, amount1) = $.pool.mint(address(this), tickLower, tickUpper, liquidity, "");
        }
    }

    /// @dev Collapse a Uniswap V3 range: burn the principal liquidity, sweep all
    ///      owed tokens (principal + accrued swap fees), split the CDP portion
    ///      and forward it to the Arcanum accumulator, then return the net amounts.
    function _burnPosition(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 burned0, uint256 burned1, uint256 fees0, uint256 fees1)
    {
        if (liquidity > 0) {
            (burned0, burned1) = $.pool.burn(tickLower, tickUpper, liquidity);
        }

        (uint128 collect0, uint128 collect1) = $.pool.collect(address(this), tickLower, tickUpper, type(uint128).max, type(uint128).max);

        // Fix #6: compare in uint256 space to avoid truncation
        fees0 = uint256(collect0) > burned0 ? uint256(collect0) - burned0 : 0;
        fees1 = uint256(collect1) > burned1 ? uint256(collect1) - burned1 : 0;

        // Accumulate total fees collected
        if (fees0 > 0) $.totalFeesCollected0 += fees0;
        if (fees1 > 0) $.totalFeesCollected1 += fees1;

        // Fix #5: Forward CDP fee share of BOTH tokens and notify the accumulator.
        if ((fees0 > 0 || fees1 > 0) && $.cdp != address(0)) {
            uint256 cdpFees0 = (fees0 * $.cdpFeeShare) / HUNDRED_PERCENT;
            uint256 cdpFees1 = (fees1 * $.cdpFeeShare) / HUNDRED_PERCENT;
            if (cdpFees0 > 0) $.token0.safeTransfer($.cdp, cdpFees0);
            if (cdpFees1 > 0) $.token1.safeTransfer($.cdp, cdpFees1);
            if (cdpFees0 > 0 || cdpFees1 > 0) {
                IArcanum($.cdp).notifyFees(cdpFees1, cdpFees0);
            }
            emit FeesDistributed(cdpFees0, cdpFees1, fees0 - cdpFees0, fees1 - cdpFees1);
        }
    }

    /// @dev Convenience overload — collapses all three positions (wide + base + limit).
    function _withdrawAllLiquidity(ALMStorage storage $) internal {
        _withdrawAllLiquidity($, true);
    }

    /// @dev Remove positions' liquidity. If `includeLimit` is false the limit
    ///      order stays deployed (used during the active rebalance second pass).
    function _withdrawAllLiquidity(ALMStorage storage $, bool includeLimit) internal {
        (uint128 wideLiq,,,,) = _readPosition($, $.wideLower, $.wideUpper);
        (uint128 baseLiq,,,,) = _readPosition($, $.baseLower, $.baseUpper);

        if (wideLiq > 0) _burnPosition($, $.wideLower, $.wideUpper, wideLiq);
        if (baseLiq > 0) _burnPosition($, $.baseLower, $.baseUpper, baseLiq);

        if (includeLimit) {
            (uint128 limitLiq,,,,) = _readPosition($, $.limitLower, $.limitUpper);
            if (limitLiq > 0) _burnPosition($, $.limitLower, $.limitUpper, limitLiq);
        }
    }

    /// @dev Deploy all three tiers without an external swap (deposit / withdraw / passive rebalance).
    function _placePositions(ALMStorage storage $, int24 tick) internal {
        ExternalRebalanceParams memory noSwap;
        _placePositions($, tick, noSwap);
    }

    /// @dev Compute position bounds and deploy liquidity around the given tick.
    ///      When `swapParams.swapper` is set, the residual token imbalance is routed
    ///      through an external aggregator instead of being placed as a limit order.
    ///      This two-path design lets the active rebalance execute a swap in the first
    ///      pass and then cleanly redeploy all three tiers in the second pass.
    function _placePositions(ALMStorage storage $, int24 tick, ExternalRebalanceParams memory swapParams) internal {
        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();

        (int24 wl, int24 wu, int24 bl, int24 bu, int24 tickFloor, int24 tickCeil) = TransmuterLib.computePositionBounds(
            tick, $.tickSpacing, $.maxTick, $.wideLowerThreshold, $.wideUpperThreshold, $.baseLowerThreshold, $.baseUpperThreshold
        );
        $.wideLower = wl;
        $.wideUpper = wu;
        $.baseLower = bl;
        $.baseUpper = bu;

        uint256 balance0 = getBalance0();
        uint256 balance1 = getBalance1();

        // 1. Wide range — allocated fraction of total liquidity
        if ($.wideRangeWeight > 0) {
            uint128 wideLiq = TransmuterLib.liquidityForAmounts(wl, wu, balance0, balance1, sqrtRatioX96);
            wideLiq = uint128((uint256(wideLiq) * $.wideRangeWeight) / HUNDRED_PERCENT);
            (uint256 u0, uint256 u1) = _addLiquidity($, wl, wu, wideLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 2. Base range — all remaining liquidity that fits the range
        {
            uint128 baseLiq = TransmuterLib.liquidityForAmounts(bl, bu, balance0, balance1, sqrtRatioX96);
            (uint256 u0, uint256 u1) = _addLiquidity($, bl, bu, baseLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 3. Route the leftover: external swap when an aggregator is provided,
        //    otherwise absorb the residual as a single-sided limit order.
        if (swapParams.swapper != address(0)) {
            _executeAggregatorSwap($, swapParams);
        } else {
            (int24 ll, int24 lu, uint128 lliq) =
                TransmuterLib.decideLimitOrder(tickFloor, tickCeil, $.limitLowerThreshold, $.limitUpperThreshold, balance0, balance1, sqrtRatioX96);
            if (lliq > 0) _addLiquidity($, ll, lu, lliq);
            $.limitLower = ll;
            $.limitUpper = lu;
        }

        $.lastTick = tick;
    }

    // ═══════════════════════════════════════════════════════════
    //               INTERNAL — EXTERNAL REBALANCE SWAP
    // ═══════════════════════════════════════════════════════════

    /// @dev Route a token swap through a whitelisted DEX aggregator with slippage guard.
    ///      Approves exactly `sentAmount`, calls the aggregator, zeros any leftover
    ///      approval, and verifies the received output meets `minRebalanceOut`.
    function _executeAggregatorSwap(ALMStorage storage $, ExternalRebalanceParams memory params) internal {
        if (params.sentAmount == 0) revert AzothErrors.ZeroAmount();
        if (!$.allowedSwappers[params.swapper]) revert AzothErrors.NotAuthorized();
        if (params.swapper == address(this) || params.swapper == $.cdp || params.swapper == $.vault) {
            revert AzothErrors.NotAuthorized();
        }

        IERC20 tokenIn = params.isZeroForOne ? $.token0 : $.token1;
        IERC20 tokenOut = params.isZeroForOne ? $.token1 : $.token0;

        uint256 outBefore = tokenOut.balanceOf(address(this));

        tokenIn.forceApprove(params.swapper, params.sentAmount);
        (bool success,) = params.swapper.call(params.payload);
        if (!success) revert AzothErrors.SwapFailed();

        uint256 remaining = tokenIn.allowance(address(this), params.swapper);
        if (remaining > 0) tokenIn.forceApprove(params.swapper, 0);

        uint256 received = tokenOut.balanceOf(address(this)) - outBefore;
        if (received < params.minRebalanceOut) revert AzothErrors.SlippageExceeded();
    }
}
