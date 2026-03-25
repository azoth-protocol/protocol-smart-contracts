// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { ERC20Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IUniswapV3MintCallback } from "@uniswap/v3-core/contracts/interfaces/callback/IUniswapV3MintCallback.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v3-periphery/contracts/libraries/LiquidityAmounts.sol";
import { PositionKey } from "@uniswap/v3-periphery/contracts/libraries/PositionKey.sol";
import { IAzothALM } from "./interfaces/IAzothALM.sol";
import { AzothErrors } from "./libraries/AzothErrors.sol";

/// @title AzothALM — Automated Liquidity Manager
/// @notice Manages 3-position Uniswap V3 liquidity (Wide + Base + Limit) via direct pool calls.
contract AzothALM is IAzothALM, ERC20Upgradeable, ReentrancyGuard, UUPSUpgradeable, IUniswapV3MintCallback {
    using SafeERC20 for IERC20;

    uint24 constant HUNDRED_PERCENT = 1e6;
    uint24 constant MINIMUM_LIQUIDITY = 1e3;

    // EIP-7201 namespaced storage
    // keccak256(abi.encode(uint256(keccak256("azoth.alm.storage")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE_SLOT = 0x9e5b6b0db2c3e9f53a99e8f6efa1e7abca5e2d1c3b4a5f6e7d8c9b0a1f2e3d00;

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

    function initialize(
        address _pool,
        address _owner,
        address _keeper,
        int24 _baseThreshold,
        int24 _wideThreshold,
        int24 _limitThreshold,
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
        $.baseThreshold = _baseThreshold;
        $.wideThreshold = _wideThreshold;
        $.limitThreshold = _limitThreshold;
        $.wideRangeWeight = _wideRangeWeight;
        $.cdpFeeShare = _cdpFeeShare;
        $.period = _period;
        $.maxTwapDeviation = _maxTwapDeviation;
        $.twapDuration = _twapDuration;
        $.maxTotalSupply = _maxTotalSupply;
    }

    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
    }

    // ═══════════════════════════════════════════════════════════
    //                         MODIFIERS
    // ═══════════════════════════════════════════════════════════

    modifier onlyVault() {
        if (msg.sender != _getStorage().vault) revert AzothErrors.NotVault();
        _;
    }

    modifier onlyKeeper() {
        ALMStorage storage $ = _getStorage();
        if (msg.sender != $.keeper && msg.sender != $.owner) revert AzothErrors.NotKeeper();
        _;
    }

    // ═══════════════════════════════════════════════════════════
    //                       DEPOSIT / WITHDRAW
    // ═══════════════════════════════════════════════════════════

    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 amount0Min, uint256 amount1Min, address to)
        external
        override
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        ALMStorage storage $ = _getStorage();
        if (to == address(0) || to == address(this)) revert AzothErrors.InvalidRecipient();
        if (amount0Desired == 0 && amount1Desired == 0) revert AzothErrors.ZeroDeposit();

        // Poke all positions to update fee accounting
        _pokePositions($);

        uint256 _totalSupply = totalSupply();
        (uint256 total0, uint256 total1) = _getTotalAmounts($);

        (shares, amount0, amount1) = _calcSharesAndAmounts(_totalSupply, total0, total1, amount0Desired, amount1Desired);
        if (shares == 0) revert AzothErrors.ZeroShares();
        if (amount0 < amount0Min) revert AzothErrors.SlippageAmount0();
        if (amount1 < amount1Min) revert AzothErrors.SlippageAmount1();

        // Lock minimum liquidity on first deposit
        if (_totalSupply == 0) {
            _mint(address(0xdead), MINIMUM_LIQUIDITY);
        }

        // Pull tokens
        if (amount0 > 0) $.token0.safeTransferFrom(msg.sender, address(this), amount0);
        if (amount1 > 0) $.token1.safeTransferFrom(msg.sender, address(this), amount1);

        // Distribute into existing positions proportionally
        _totalSupply = _totalSupply == 0 ? _totalSupply + MINIMUM_LIQUIDITY : _totalSupply;
        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();
        uint256 dep0 = amount0;
        uint256 dep1 = amount1;

        int24[2][3] memory positions = _getPositions($);
        for (uint256 i; i < 3; i++) {
            (uint128 posLiq,,,,) = _position($, positions[i][0], positions[i][1]);
            if (posLiq > 0) {
                uint128 liqToMint = uint128(Math.mulDiv(posLiq, shares, _totalSupply));
                uint128 liqFromAmounts = _liquidityForAmounts(positions[i][0], positions[i][1], dep0, dep1, sqrtRatioX96);
                liqToMint = liqToMint > liqFromAmounts ? liqFromAmounts : liqToMint;
                (uint256 u0, uint256 u1) = _mintLiquidity($, positions[i][0], positions[i][1], liqToMint);
                dep0 -= u0;
                dep1 -= u1;
            }
        }

        _mint(to, shares);
        if (totalSupply() > $.maxTotalSupply) revert AzothErrors.MaxSupplyExceeded();

        emit Deposit(msg.sender, to, shares, amount0, amount1);
    }

    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external
        override
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        ALMStorage storage $ = _getStorage();
        if (shares == 0) revert AzothErrors.ZeroShares();
        if (to == address(0) || to == address(this)) revert AzothErrors.InvalidRecipient();

        uint256 _totalSupply = totalSupply();
        _burn(msg.sender, shares);

        // Proportional idle balances
        amount0 = (getBalance0() * shares) / _totalSupply;
        amount1 = (getBalance1() * shares) / _totalSupply;

        // Burn proportional liquidity from each position
        {
            (uint256 a0, uint256 a1) = _burnLiquidityShare($, $.wideLower, $.wideUpper, shares, _totalSupply);
            amount0 += a0;
            amount1 += a1;
        }
        {
            (uint256 a0, uint256 a1) = _burnLiquidityShare($, $.baseLower, $.baseUpper, shares, _totalSupply);
            amount0 += a0;
            amount1 += a1;
        }
        {
            (uint256 a0, uint256 a1) = _burnLiquidityShare($, $.limitLower, $.limitUpper, shares, _totalSupply);
            amount0 += a0;
            amount1 += a1;
        }
        if (amount0 < amount0Min) revert AzothErrors.SlippageAmount0();
        if (amount1 < amount1Min) revert AzothErrors.SlippageAmount1();

        if (amount0 > 0) $.token0.safeTransfer(to, amount0);
        if (amount1 > 0) $.token1.safeTransfer(to, amount1);

        emit Withdraw(msg.sender, to, shares, amount0, amount1);
    }

    // ═══════════════════════════════════════════════════════════
    //                        REBALANCE
    // ═══════════════════════════════════════════════════════════

    /// @notice Passive rebalance: withdraw all → send CDP fees → redeploy (compounds 90%).
    function rebalance() external override nonReentrant onlyKeeper {
        ALMStorage storage $ = _getStorage();
        if (block.timestamp < $.lastTimestamp + $.period) revert AzothErrors.RebalanceTooSoon();
        _checkTwap($);
        _withdrawAllLiquidity($);
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);
        emit Rebalance(tick, getBalance0(), getBalance1(), totalSupply());
    }

    /// @notice Active rebalance with external swap to restore balance.
    function activeRebalance(ExternalRebalanceParams memory swapParams) external override nonReentrant onlyKeeper {
        ALMStorage storage $ = _getStorage();
        if (swapParams.swapper == address(0)) revert AzothErrors.ZeroSwapper();
        _checkTwap($);

        // Step 1: withdraw all
        _withdrawAllLiquidity($);

        // Step 2: place positions (some leftover will exist)
        (, int24 tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);

        // Step 3: swap the imbalance via external router
        _swapImbalance($, swapParams);

        _checkTwap($);

        // Step 4: withdraw and redeploy balanced
        _withdrawAllLiquidity($);
        (, tick,,,,,) = $.pool.slot0();
        _placePositions($, tick);

        emit Rebalance(tick, getBalance0(), getBalance1(), totalSupply());
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    function getTotalAmounts() public view override returns (uint256 total0, uint256 total1) {
        return _getTotalAmounts(_getStorage());
    }

    function getBalance0() public view override returns (uint256) {
        return _getStorage().token0.balanceOf(address(this));
    }

    function getBalance1() public view override returns (uint256) {
        return _getStorage().token1.balanceOf(address(this));
    }

    function getPositions() public view override returns (int24[2][3] memory) {
        return _getPositions(_getStorage());
    }

    function pool() external view override returns (IUniswapV3Pool) {
        return _getStorage().pool;
    }

    function token0() external view override returns (address) {
        return address(_getStorage().token0);
    }

    function token1() external view override returns (address) {
        return address(_getStorage().token1);
    }

    // ═══════════════════════════════════════════════════════════
    //                     UNISWAP CALLBACK
    // ═══════════════════════════════════════════════════════════

    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external override {
        ALMStorage storage $ = _getStorage();
        if (msg.sender != address($.pool)) revert AzothErrors.NotPool();
        if (amount0Owed > 0) $.token0.safeTransfer(msg.sender, amount0Owed);
        if (amount1Owed > 0) $.token1.safeTransfer(msg.sender, amount1Owed);
    }

    // ═══════════════════════════════════════════════════════════
    //                      ADMIN SETTERS
    // ═══════════════════════════════════════════════════════════

    function setVault(address _vault) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().vault = _vault;
    }

    function setCDP(address _cdp) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().cdp = _cdp;
    }

    function setKeeper(address _keeper) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        _getStorage().keeper = _keeper;
    }

    function setCdpFeeShare(uint24 _cdpFeeShare) external {
        if (msg.sender != _getStorage().owner) revert AzothErrors.NotOwner();
        if (_cdpFeeShare > HUNDRED_PERCENT) revert AzothErrors.FeeShareTooHigh();
        _getStorage().cdpFeeShare = _cdpFeeShare;
    }

    // ═══════════════════════════════════════════════════════════
    //                        INTERNALS
    // ═══════════════════════════════════════════════════════════

    function _getTotalAmounts(ALMStorage storage $) internal view returns (uint256 total0, uint256 total1) {
        total0 = $.token0.balanceOf(address(this));
        total1 = $.token1.balanceOf(address(this));

        int24[2][3] memory positions = _getPositions($);
        for (uint256 i; i < 3; i++) {
            (uint128 liq,,,,) = _position($, positions[i][0], positions[i][1]);
            if (liq > 0) {
                (uint256 a0, uint256 a1) = _amountsForLiquidity($, positions[i][0], positions[i][1], liq, false);
                total0 += a0;
                total1 += a1;
            }
        }
    }

    function _getPositions(ALMStorage storage $) internal view returns (int24[2][3] memory) {
        return [[$.wideLower, $.wideUpper], [$.baseLower, $.baseUpper], [$.limitLower, $.limitUpper]];
    }

    function _position(ALMStorage storage $, int24 tickLower, int24 tickUpper) internal view returns (uint128, uint256, uint256, uint128, uint128) {
        bytes32 key = PositionKey.compute(address(this), tickLower, tickUpper);
        return $.pool.positions(key);
    }

    function _mintLiquidity(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity) internal returns (uint256 amount0, uint256 amount1) {
        if (liquidity > 0) {
            (amount0, amount1) = $.pool.mint(address(this), tickLower, tickUpper, liquidity, "");
        }
    }

    function _burnAndCollect(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 burned0, uint256 burned1, uint128 fees0, uint128 fees1)
    {
        if (liquidity > 0) {
            (burned0, burned1) = $.pool.burn(tickLower, tickUpper, liquidity);
        }

        (uint128 collect0, uint128 collect1) = $.pool.collect(address(this), tickLower, tickUpper, type(uint128).max, type(uint128).max);

        fees0 = uint128(collect0) - uint128(burned0);
        fees1 = uint128(collect1) - uint128(burned1);

        // Send CDP fee share immediately
        if ((fees0 > 0 || fees1 > 0) && $.cdp != address(0)) {
            uint128 cdpFees0 = (fees0 * $.cdpFeeShare) / HUNDRED_PERCENT;
            uint128 cdpFees1 = (fees1 * $.cdpFeeShare) / HUNDRED_PERCENT;
            if (cdpFees0 > 0) $.token0.safeTransfer($.cdp, cdpFees0);
            if (cdpFees1 > 0) $.token1.safeTransfer($.cdp, cdpFees1);
            emit FeesDistributed(cdpFees0, cdpFees1, fees0 - cdpFees0, fees1 - cdpFees1);
        }
    }

    function _burnLiquidityShare(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint256 shares, uint256 _totalSupply)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        (uint128 totalLiq,,,,) = _position($, tickLower, tickUpper);
        uint128 liquidity = uint128(Math.mulDiv(totalLiq, shares, _totalSupply));

        if (liquidity > 0) {
            (uint256 b0, uint256 b1, uint128 f0, uint128 f1) = _burnAndCollect($, tickLower, tickUpper, liquidity);
            amount0 = b0 + ((uint256(f0) * shares) / _totalSupply);
            amount1 = b1 + ((uint256(f1) * shares) / _totalSupply);
        }
    }

    function _withdrawAllLiquidity(ALMStorage storage $) internal {
        (uint128 wideLiq,,,,) = _position($, $.wideLower, $.wideUpper);
        (uint128 baseLiq,,,,) = _position($, $.baseLower, $.baseUpper);
        (uint128 limitLiq,,,,) = _position($, $.limitLower, $.limitUpper);

        if (wideLiq > 0) _burnAndCollect($, $.wideLower, $.wideUpper, wideLiq);
        if (baseLiq > 0) _burnAndCollect($, $.baseLower, $.baseUpper, baseLiq);
        if (limitLiq > 0) _burnAndCollect($, $.limitLower, $.limitUpper, limitLiq);
    }

    function _placePositions(ALMStorage storage $, int24 tick) internal {
        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();
        int24 _tickSpacing = $.tickSpacing;

        int24 tickFloor = _floor(tick, _tickSpacing);
        int24 tickCeil = tickFloor + _tickSpacing;
        int24 _maxTick = $.maxTick;

        $.wideLower = _boundTick(tickFloor - $.wideThreshold, _maxTick);
        $.wideUpper = _boundTick(tickCeil + $.wideThreshold, _maxTick);
        $.baseLower = _boundTick(tickFloor - $.baseThreshold, _maxTick);
        $.baseUpper = _boundTick(tickCeil + $.baseThreshold, _maxTick);

        uint256 balance0 = getBalance0();
        uint256 balance1 = getBalance1();

        // 1. Wide position
        if ($.wideRangeWeight > 0) {
            uint128 wideLiq = _liquidityForAmounts($.wideLower, $.wideUpper, balance0, balance1, sqrtRatioX96);
            wideLiq = uint128((uint256(wideLiq) * $.wideRangeWeight) / HUNDRED_PERCENT);
            (uint256 u0, uint256 u1) = _mintLiquidity($, $.wideLower, $.wideUpper, wideLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 2. Base position — all remaining liquidity that fits
        {
            uint128 baseLiq = _liquidityForAmounts($.baseLower, $.baseUpper, balance0, balance1, sqrtRatioX96);
            (uint256 u0, uint256 u1) = _mintLiquidity($, $.baseLower, $.baseUpper, baseLiq);
            balance0 -= u0;
            balance1 -= u1;
        }

        // 3. Limit order — single-sided with leftover
        int24 bidLower = tickFloor - $.limitThreshold;
        int24 bidUpper = tickFloor;
        int24 askLower = tickCeil;
        int24 askUpper = tickCeil + $.limitThreshold;

        uint128 bidLiq = _liquidityForAmounts(bidLower, bidUpper, balance0, balance1, sqrtRatioX96);
        uint128 askLiq = _liquidityForAmounts(askLower, askUpper, balance0, balance1, sqrtRatioX96);

        if (bidLiq > askLiq) {
            _mintLiquidity($, bidLower, bidUpper, bidLiq);
            $.limitLower = bidLower;
            $.limitUpper = bidUpper;
        } else {
            _mintLiquidity($, askLower, askUpper, askLiq);
            $.limitLower = askLower;
            $.limitUpper = askUpper;
        }

        $.lastTimestamp = uint40(block.timestamp);
        $.lastTick = tick;
    }

    function _pokePositions(ALMStorage storage $) internal {
        int24[2][3] memory positions = _getPositions($);
        for (uint256 i; i < 3; i++) {
            (uint128 liq,,,,) = _position($, positions[i][0], positions[i][1]);
            if (liq > 0) $.pool.burn(positions[i][0], positions[i][1], 0);
        }
    }

    function _swapImbalance(ALMStorage storage $, ExternalRebalanceParams memory params) internal {
        if (params.sentAmount == 0) revert AzothErrors.ZeroAmount();

        IERC20 tokenIn = params.isZeroForOne ? $.token0 : $.token1;
        IERC20 tokenOut = params.isZeroForOne ? $.token1 : $.token0;

        uint256 outBefore = tokenOut.balanceOf(address(this));

        tokenIn.safeIncreaseAllowance(params.swapper, params.sentAmount);
        (bool success,) = params.swapper.call(params.payload);
        if (!success) revert AzothErrors.SwapFailed();
        // Clear any remaining allowance
        uint256 remaining = tokenIn.allowance(address(this), params.swapper);
        if (remaining > 0) tokenIn.forceApprove(params.swapper, 0);

        uint256 received = tokenOut.balanceOf(address(this)) - outBefore;
        if (received < params.minRebalanceOut) revert AzothErrors.SlippageExceeded();
    }

    function _checkTwap(ALMStorage storage $) internal view {
        (, int24 tick,,,,,) = $.pool.slot0();
        int24 twapTick = _getTwap($);
        int24 deviation = tick > twapTick ? tick - twapTick : twapTick - tick;
        if (deviation > $.maxTwapDeviation) revert AzothErrors.TwapDeviation();
    }

    function _getTwap(ALMStorage storage $) internal view returns (int24) {
        uint32 _twapDuration = $.twapDuration;
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = _twapDuration;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = $.pool.observe(secondsAgos);
        return int24((tickCumulatives[1] - tickCumulatives[0]) / int56(int32(_twapDuration)));
    }

    // ═══════════════════════════════════════════════════════════
    //                       MATH HELPERS
    // ═══════════════════════════════════════════════════════════

    function _calcSharesAndAmounts(uint256 _totalSupply, uint256 total0, uint256 total1, uint256 amount0Desired, uint256 amount1Desired)
        internal
        pure
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (_totalSupply == 0) {
            amount0 = amount0Desired;
            amount1 = amount1Desired;
            shares = (amount0 > amount1 ? amount0 : amount1) - MINIMUM_LIQUIDITY;
        } else if (total0 == 0) {
            amount1 = amount1Desired;
            shares = (amount1 * _totalSupply) / total1;
        } else if (total1 == 0) {
            amount0 = amount0Desired;
            shares = (amount0 * _totalSupply) / total0;
        } else {
            uint256 cross0 = amount0Desired * total1;
            uint256 cross1 = amount1Desired * total0;
            uint256 cross = cross0 > cross1 ? cross1 : cross0;
            if (cross == 0) revert AzothErrors.ZeroCross();
            amount0 = (cross - 1) / total1 + 1;
            amount1 = (cross - 1) / total0 + 1;
            shares = (cross * _totalSupply) / total0 / total1;
        }
    }

    function _liquidityForAmounts(int24 tickLower, int24 tickUpper, uint256 amount0, uint256 amount1, uint160 sqrtRatioX96) internal pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtRatioX96, TickMath.getSqrtRatioAtTick(tickLower), TickMath.getSqrtRatioAtTick(tickUpper), amount0, amount1
        );
    }

    function _amountsForLiquidity(ALMStorage storage $, int24 tickLower, int24 tickUpper, uint128 liquidity, bool roundUp)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        (uint160 sqrtRatioX96,,,,,,) = $.pool.slot0();
        uint160 sqrtA = TickMath.getSqrtRatioAtTick(tickLower);
        uint160 sqrtB = TickMath.getSqrtRatioAtTick(tickUpper);
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);

        if (sqrtRatioX96 <= sqrtA) {
            amount0 = _getAmount0(sqrtA, sqrtB, liquidity, roundUp);
        } else if (sqrtRatioX96 < sqrtB) {
            amount0 = _getAmount0(sqrtRatioX96, sqrtB, liquidity, roundUp);
            amount1 = _getAmount1(sqrtA, sqrtRatioX96, liquidity, roundUp);
        } else {
            amount1 = _getAmount1(sqrtA, sqrtB, liquidity, roundUp);
        }
    }

    function _getAmount0(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) internal pure returns (uint256) {
        if (roundUp) {
            return Math.mulDiv(uint256(liq) << 96, sqrtB - sqrtA, sqrtB, Math.Rounding.Ceil) / sqrtA + 1;
        }
        return Math.mulDiv(uint256(liq) << 96, sqrtB - sqrtA, sqrtB) / sqrtA;
    }

    function _getAmount1(uint160 sqrtA, uint160 sqrtB, uint128 liq, bool roundUp) internal pure returns (uint256) {
        if (roundUp) {
            return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96, Math.Rounding.Ceil);
        }
        return Math.mulDiv(liq, sqrtB - sqrtA, 1 << 96);
    }

    function _floor(int24 tick, int24 _tickSpacing) internal pure returns (int24) {
        int24 compressed = tick / _tickSpacing;
        if (tick < 0 && tick % _tickSpacing != 0) compressed--;
        return compressed * _tickSpacing;
    }

    function _boundTick(int24 tick, int24 _maxTick) internal pure returns (int24) {
        if (tick < -_maxTick) return -_maxTick;
        if (tick > _maxTick) return _maxTick;
        return tick;
    }
}
