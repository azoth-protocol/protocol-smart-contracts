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
        _checkTwap($);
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
        _checkTwap($);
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
        _checkTwap($);
        _withdrawAllLiquidity($);
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);
        $.lastRebalanceTimestamp = uint40(block.timestamp);
        emit Rebalance(tick, getBalance0(), getBalance1(), totalSupply());
    }

    /// @notice Active rebalance with an external DEX swap to restore token balance.
    ///         Use when price has drifted far enough that the base range is mostly single-sided.
    /// @param swapParams  Parameters for the external swap (token direction, amount, swapper, calldata).
    function activeRebalance(ExternalRebalanceParams memory swapParams) external override nonReentrant onlyKeeper whenNotPaused {
        ALMStorage storage $ = _getStorage();
        if (swapParams.swapper == address(0)) revert AzothErrors.ZeroSwapper();
        _checkTwap($);

        // Step 1: collapse all positions
        _withdrawAllLiquidity($);

        // Step 2: initial deploy (will leave an imbalance)
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);

        // Step 3: swap the imbalance via external aggregator
        _swapImbalance($, swapParams);

        _checkTwap($);

        // Step 4: collapse again and redeploy balanced
        _withdrawAllLiquidity($);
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
        return _getPositions(_getStorage());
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
    ///      Unclaimed fees are discounted by `cdpFeeShare` because that portion will be
    ///      forwarded to the CDP on collection — it is not redeemable by LP holders.
    ///      Without this discount, share prices are systematically overstated, causing
    ///      new depositors to receive fewer shares than fair value and withdrawers to
    ///      trigger fee collection that reduces the pool by more than their share price implied.
    function _getTotalAmounts(ALMStorage storage $) internal view returns (uint256 total0, uint256 total1) {
        total0 = $.token0.balanceOf(address(this));
        total1 = $.token1.balanceOf(address(this));

        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();
        int24[2][3] memory positions = _getPositions($);
        for (uint256 i; i < 3; i++) {
            (uint256 pos0, uint256 pos1) = _positionAmounts($, sqrtRatioX96, positions[i][0], positions[i][1]);
            total0 += pos0;
            total1 += pos1;
        }
    }

    /// @dev Compute the total value of a single position: principal + discounted unclaimed fees.
    ///      Split into principal + fee helpers to stay within EVM stack limits.
    function _positionAmounts(ALMStorage storage $, uint160 sqrtRatioX96, int24 tickLower, int24 tickUpper)
        internal
        view
        returns (uint256 amt0, uint256 amt1)
    {
        (uint128 liq,,,,) = _position($, tickLower, tickUpper);
        if (liq == 0) return (0, 0);

        (amt0, amt1) = TransmuterLib.amountsForLiquidity(sqrtRatioX96, tickLower, tickUpper, liq, false);

        (uint256 fee0, uint256 fee1) = _discountedFees($, tickLower, tickUpper);
        amt0 += fee0;
        amt1 += fee1;
    }

    /// @dev Compute unclaimed fees for a position, discounted by the CDP fee share.
    function _discountedFees(ALMStorage storage $, int24 tickLower, int24 tickUpper) internal view returns (uint256 fee0, uint256 fee1) {
        (uint128 liq, uint256 fg0, uint256 fg1, uint128 owed0, uint128 owed1) = _position($, tickLower, tickUpper);
        if (liq == 0) return (0, 0);

        (fee0, fee1) = TransmuterLib.computeUnclaimedFees($.pool, tickLower, tickUpper, liq, fg0, fg1, owed0, owed1);
        uint24 feeShare = $.cdpFeeShare;
        fee0 -= (fee0 * feeShare) / HUNDRED_PERCENT;
        fee1 -= (fee1 * feeShare) / HUNDRED_PERCENT;
    }

    /// @dev Return the [lower, upper] tick arrays for all three positions.
    function _getPositions(ALMStorage storage $) internal view returns (int24[2][3] memory) {
        return [[$.wideLower, $.wideUpper], [$.baseLower, $.baseUpper], [$.limitLower, $.limitUpper]];
    }

    /// @dev Read a pool position tuple (liquidity, feeGrowth, tokens owed).
    function _position(ALMStorage storage $, int24 tickLower, int24 tickUpper) internal view returns (uint128, uint256, uint256, uint128, uint128) {
        bytes32 key = PositionKey.compute(address(this), tickLower, tickUpper);
        return $.pool.positions(key);
    }

    // ═══════════════════════════════════════════════════════════
    //                INTERNAL — LIQUIDITY MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @dev Mint liquidity in a position and return actual amounts used.
    function _mintLiquidity(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity) internal returns (uint256 amount0, uint256 amount1) {
        if (liquidity > 0) {
            (amount0, amount1) = $.pool.mint(address(this), tickLower, tickUpper, liquidity, "");
        }
    }

    /// @dev Burn `liquidity` from a position, collect all tokens + fees, then distribute the CDP fee share.
    ///      Returns amounts burned (principal) and fee amounts after CDP split.
    function _burnAndCollect(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity)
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

    /// @dev Remove all three positions' liquidity at once.
    function _withdrawAllLiquidity(ALMStorage storage $) internal {
        (uint128 wideLiq,,,,) = _position($, $.wideLower, $.wideUpper);
        (uint128 baseLiq,,,,) = _position($, $.baseLower, $.baseUpper);
        (uint128 limitLiq,,,,) = _position($, $.limitLower, $.limitUpper);

        if (wideLiq > 0) _burnAndCollect($, $.wideLower, $.wideUpper, wideLiq);
        if (baseLiq > 0) _burnAndCollect($, $.baseLower, $.baseUpper, baseLiq);
        if (limitLiq > 0) _burnAndCollect($, $.limitLower, $.limitUpper, limitLiq);
    }

    /// @dev Compute and deploy the three positions at the current tick.
    ///      Position bounds are calculated via TransmuterLib tick helpers.
    function _placePositions(ALMStorage storage $, int24 tick) internal {
        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();
        int24 _tickSpacing = $.tickSpacing;

        int24 tickFloor = TransmuterLib.floorTick(tick, _tickSpacing);
        int24 tickCeil = tickFloor + _tickSpacing;
        int24 _maxTick = $.maxTick;

        $.wideLower = TransmuterLib.boundTick(tickFloor - $.wideLowerThreshold, _maxTick);
        $.wideUpper = TransmuterLib.boundTick(tickCeil + $.wideUpperThreshold, _maxTick);
        $.baseLower = TransmuterLib.boundTick(tickFloor - $.baseLowerThreshold, _maxTick);
        $.baseUpper = TransmuterLib.boundTick(tickCeil + $.baseUpperThreshold, _maxTick);

        uint256 balance0 = getBalance0();
        uint256 balance1 = getBalance1();

        // 1. Wide range — allocated fraction of total liquidity
        if ($.wideRangeWeight > 0) {
            uint128 wideLiq = TransmuterLib.liquidityForAmounts($.wideLower, $.wideUpper, balance0, balance1, sqrtRatioX96);
            wideLiq = uint128((uint256(wideLiq) * $.wideRangeWeight) / HUNDRED_PERCENT);
            (uint256 u0, uint256 u1) = _mintLiquidity($, $.wideLower, $.wideUpper, wideLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 2. Base range — all remaining liquidity that fits the range
        {
            uint128 baseLiq = TransmuterLib.liquidityForAmounts($.baseLower, $.baseUpper, balance0, balance1, sqrtRatioX96);
            (uint256 u0, uint256 u1) = _mintLiquidity($, $.baseLower, $.baseUpper, baseLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 3. Limit order — single-sided; placed on whichever side has more leftover
        int24 bidLower = tickFloor - $.limitLowerThreshold;
        int24 bidUpper = tickFloor;
        int24 askLower = tickCeil;
        int24 askUpper = tickCeil + $.limitUpperThreshold;

        uint128 bidLiq = TransmuterLib.liquidityForAmounts(bidLower, bidUpper, balance0, balance1, sqrtRatioX96);
        uint128 askLiq = TransmuterLib.liquidityForAmounts(askLower, askUpper, balance0, balance1, sqrtRatioX96);

        if (bidLiq > askLiq) {
            _mintLiquidity($, bidLower, bidUpper, bidLiq);
            $.limitLower = bidLower;
            $.limitUpper = bidUpper;
        } else {
            _mintLiquidity($, askLower, askUpper, askLiq);
            $.limitLower = askLower;
            $.limitUpper = askUpper;
        }

        $.lastTick = tick;
    }

    // ═══════════════════════════════════════════════════════════
    //               INTERNAL — EXTERNAL REBALANCE SWAP
    // ═══════════════════════════════════════════════════════════

    /// @dev Execute the external swap for active rebalance, with slippage protection.
    function _swapImbalance(ALMStorage storage $, ExternalRebalanceParams memory params) internal {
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

    // ═══════════════════════════════════════════════════════════
    //                 INTERNAL — TWAP VALIDATION
    // ═══════════════════════════════════════════════════════════

    /// @dev Revert if the current spot tick deviates more than `maxTwapDeviation` from the TWAP.
    ///      Prevents rebalancing when price is being actively manipulated.
    function _checkTwap(ALMStorage storage $) internal view {
        (, int24 tick,,,,,) = $.pool.slot0();
        int24 twapTick = TransmuterLib.getTwap($.pool, $.twapDuration);
        int24 deviation = tick > twapTick ? tick - twapTick : twapTick - tick;
        if (deviation > $.maxTwapDeviation) revert AzothErrors.TwapDeviation();
    }
}
