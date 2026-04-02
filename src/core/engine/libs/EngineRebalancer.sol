// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";
import { IAzothConfig } from "../../../interfaces/IAzothConfig.sol";
import { EngineRanges } from "./EngineRanges.sol";

library EngineRebalancer {
    using SafeERC20 for IERC20;

    // ─── Errors ──────────────────────────────────────────────────
    error CooldownActive();
    error InsufficientTickMove();
    error InvalidRouter();
    error SwapFailed();
    error SlippageSwap();
    error TwapDeviation();

    // ─── Structs ─────────────────────────────────────────────────

    struct SwapInstruction {
        bool sellA;
        uint256 sellAmount;
        address router;
        bytes routerPayload;
        uint256 minReceived;
    }

    struct ALMState {
        IAzothConfig config;
        bytes32 poolId;
        IUniswapV3Pool uniPool;
        IERC20 tokenA;
        IERC20 tokenB;
        uint8 decimalsA;
        uint8 decimalsB;
        int24 maxUsableTick;
        int24 wLower;
        int24 wUpper;
        int24 bLower;
        int24 bUpper;
        int24 lLower;
        int24 lUpper;
        int24 anchorTick;
        uint48 lastRebalanceAt;
        uint128 treasuryOwedA;
        uint128 treasuryOwedB;
        uint128 cdpOwedA;
        uint128 cdpOwedB;
        uint256 supplyCap;
    }

    // ═══════════════════════════════════════════════════════════════
    //  EXTERNAL FUNCTIONS
    // ═══════════════════════════════════════════════════════════════

    // ─── Rebalancing ─────────────────────────────────────────────

    function executeRebalance(ALMState storage s) external {
        _validatePreconditions(s);
        (,, uint256 feesA, uint256 feesB) = _drainAll(s);
        _splitFees(s, feesA, feesB);
        (, int24 tick,,,,,) = s.uniPool.slot0();
        _buildAndSetRanges(s, tick);
        _deployAll(s);
    }

    function executeSwapRebalance(ALMState storage s, SwapInstruction calldata ix) external {
        _validatePreconditions(s);
        if (!s.config.swapRouter(ix.router)) revert InvalidRouter();
        (,, uint256 feesA, uint256 feesB) = _drainAll(s);
        _splitFees(s, feesA, feesB);
        _executeSwap(s, ix);
        (, int24 tick,,,,,) = s.uniPool.slot0();
        _buildAndSetRanges(s, tick);
        _deployAll(s);
        _checkTwapDeviation(s);
    }

    // ─── Position Management ─────────────────────────────────────

    function pokeAll(ALMState storage s) external {
        _pokeRange(s, s.wLower, s.wUpper);
        _pokeRange(s, s.bLower, s.bUpper);
        _pokeRange(s, s.lLower, s.lUpper);
    }

    function totalHoldings(ALMState storage s) external view returns (uint256 totalA, uint256 totalB) {
        (uint256 wA, uint256 wB) = _rangeTokens(s, s.wLower, s.wUpper);
        (uint256 bA, uint256 bB) = _rangeTokens(s, s.bLower, s.bUpper);
        (uint256 lA, uint256 lB) = _rangeTokens(s, s.lLower, s.lUpper);
        (uint256 idleA, uint256 idleB) = _idleBalances(s);
        totalA = wA + bA + lA + idleA;
        totalB = wB + bB + lB + idleB;
    }

    function idleBalances(ALMState storage s) external view returns (uint256 idleA, uint256 idleB) {
        return _idleBalances(s);
    }

    // ─── Liquidity Operations ────────────────────────────────────

    function withdrawProportional(ALMState storage s, uint256 burnAmount, uint256 supply)
        external
        returns (uint256 totalPosA, uint256 totalPosB, uint256 totalFeesA, uint256 totalFeesB)
    {
        (uint256 pA, uint256 pB, uint256 fA, uint256 fB) = _withdrawRange(s, s.wLower, s.wUpper, burnAmount, supply);
        totalPosA += pA;
        totalPosB += pB;
        totalFeesA += fA;
        totalFeesB += fB;

        (pA, pB, fA, fB) = _withdrawRange(s, s.bLower, s.bUpper, burnAmount, supply);
        totalPosA += pA;
        totalPosB += pB;
        totalFeesA += fA;
        totalFeesB += fB;

        (pA, pB, fA, fB) = _withdrawRange(s, s.lLower, s.lUpper, burnAmount, supply);
        totalPosA += pA;
        totalPosB += pB;
        totalFeesA += fA;
        totalFeesB += fB;
    }

    function drainAll(ALMState storage s) external returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        return _drainAll(s);
    }

    function splitFees(ALMState storage s, uint256 feesA, uint256 feesB) external {
        _splitFees(s, feesA, feesB);
    }

    function deployAll(ALMState storage s) external {
        _deployAll(s);
    }

    function buildAndSetRanges(ALMState storage s, int24 tick) external {
        _buildAndSetRanges(s, tick);
    }

    // ─── Validation ──────────────────────────────────────────────

    function checkTwapDeviation(ALMState storage s) external view {
        _checkTwapDeviation(s);
    }

    // ═══════════════════════════════════════════════════════════════
    //  PRIVATE HELPERS
    // ═══════════════════════════════════════════════════════════════

    function _validatePreconditions(ALMState storage s) private view {
        if (s.lastRebalanceAt > 0) {
            uint32 cooldown = s.config.rebalanceCooldownSeconds();
            if (block.timestamp < uint256(s.lastRebalanceAt) + cooldown) revert CooldownActive();
        }
        (, int24 tick,,,,,) = s.uniPool.slot0();
        int24 minMove = s.config.minTickMovement();
        int24 delta = tick - s.anchorTick;
        if (delta < 0) delta = -delta;
        if (delta < minMove) revert InsufficientTickMove();
        _checkTwapDeviation(s);
    }

    function _pokeRange(ALMState storage s, int24 lower, int24 upper) private {
        if (lower == upper) return;
        s.uniPool.burn(lower, upper, 0);
    }

    function _rangeTokens(ALMState storage s, int24 lower, int24 upper) private view returns (uint256 amountA, uint256 amountB) {
        if (lower == upper) return (0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        if (liquidity == 0) return (0, 0);
        (amountA, amountB) = EngineRanges.positionTokens(s.uniPool, lower, upper, liquidity, false);
    }

    function _idleBalances(ALMState storage s) private view returns (uint256 idleA, uint256 idleB) {
        uint256 balA = s.tokenA.balanceOf(address(this));
        uint256 balB = s.tokenB.balanceOf(address(this));
        uint256 reservedA = uint256(s.treasuryOwedA) + uint256(s.cdpOwedA);
        uint256 reservedB = uint256(s.treasuryOwedB) + uint256(s.cdpOwedB);
        unchecked {
            idleA = balA > reservedA ? balA - reservedA : 0;
            idleB = balB > reservedB ? balB - reservedB : 0;
        }
    }

    function _withdrawRange(ALMState storage s, int24 lower, int24 upper, uint256 burnAmount, uint256 supply)
        private
        returns (uint256 posA, uint256 posB, uint256 feesA, uint256 feesB)
    {
        if (lower == upper) return (0, 0, 0, 0);

        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        if (liquidity == 0) return (0, 0, 0, 0);

        uint128 burnLiq = uint128(FullMath.mulDiv(uint256(liquidity), burnAmount, supply));
        if (burnLiq == 0) return (0, 0, 0, 0);

        (posA, posB) = s.uniPool.burn(lower, upper, burnLiq);

        {
            (uint256 collected0, uint256 collected1) = s.uniPool.collect(address(this), lower, upper, type(uint128).max, type(uint128).max);
            unchecked {
                feesA = collected0 > posA ? collected0 - posA : 0;
                feesB = collected1 > posB ? collected1 - posB : 0;
            }
        }
    }

    function _drainAll(ALMState storage s) private returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        (uint256 cA, uint256 cB, uint256 fA, uint256 fB) = _drainRange(s, s.wLower, s.wUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;

        (cA, cB, fA, fB) = _drainRange(s, s.bLower, s.bUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;

        (cA, cB, fA, fB) = _drainRange(s, s.lLower, s.lUpper);
        collectedA += cA;
        collectedB += cB;
        feesA += fA;
        feesB += fB;
    }

    function _drainRange(ALMState storage s, int24 lower, int24 upper) private returns (uint256 collectedA, uint256 collectedB, uint256 feesA, uint256 feesB) {
        if (lower == upper) return (0, 0, 0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = s.uniPool.positions(key);
        uint256 burned0;
        uint256 burned1;
        if (liquidity > 0) (burned0, burned1) = s.uniPool.burn(lower, upper, liquidity);
        (collectedA, collectedB) = s.uniPool.collect(address(this), lower, upper, type(uint128).max, type(uint128).max);
        unchecked {
            feesA = collectedA > burned0 ? collectedA - burned0 : 0;
            feesB = collectedB > burned1 ? collectedB - burned1 : 0;
        }
    }

    function _splitFees(ALMState storage s, uint256 feesA, uint256 feesB) private {
        if (feesA == 0 && feesB == 0) return;
        uint16 cdpBps = s.config.cdpFeeShareBps();
        uint16 protocolBps = s.config.protocolFeeShareBps();
        s.cdpOwedA += uint128(FullMath.mulDiv(feesA, cdpBps, 10_000));
        s.cdpOwedB += uint128(FullMath.mulDiv(feesB, cdpBps, 10_000));
        s.treasuryOwedA += uint128(FullMath.mulDiv(feesA, protocolBps, 10_000));
        s.treasuryOwedB += uint128(FullMath.mulDiv(feesB, protocolBps, 10_000));
    }

    function _buildAndSetRanges(ALMState storage s, int24 tick) private {
        int24 maxTick = s.maxUsableTick;
        int24 anchorTick = s.anchorTick;
        int24 tickSpacing;
        int24 wideRange;
        int24 baseRange;
        int24 limitRange;
        {
            IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
            tickSpacing = p.tickSpacing;
            wideRange = p.wideRangeTicks;
            baseRange = p.baseRangeTicks;
            limitRange = p.limitRangeTicks;
        }

        _buildAndSetRangesInner(s, tick, anchorTick, tickSpacing, wideRange, baseRange, limitRange, maxTick);
    }

    function _buildAndSetRangesInner(
        ALMState storage s,
        int24 tick,
        int24 anchorTick,
        int24 tickSpacing,
        int24 wideRange,
        int24 baseRange,
        int24 limitRange,
        int24 maxTick
    ) private {
        EngineRanges.RangeResult memory r = EngineRanges.buildRanges(tick, tickSpacing, wideRange, baseRange, limitRange, maxTick);

        s.wLower = r.wL;
        s.wUpper = r.wU;
        s.bLower = r.bL;
        s.bUpper = r.bU;
        bool above = tick >= anchorTick;
        s.lLower = above ? r.askL : r.bidL;
        s.lUpper = above ? r.askU : r.bidU;
        s.anchorTick = tick;
        s.lastRebalanceAt = uint48(block.timestamp);
    }

    function _deployAll(ALMState storage s) private {
        if (s.wLower == s.wUpper && s.bLower == s.bUpper && s.lLower == s.lUpper) return;

        (uint160 sqrtPriceX96,,,,,,) = s.uniPool.slot0();
        (uint256 availA, uint256 availB) = _idleBalances(s);
        if (availA == 0 && availB == 0) return;

        uint256 remA;
        uint256 remB;
        {
            IAzothConfig.PoolEntry memory p = s.config.getPool(s.poolId);
            uint256 wideA = FullMath.mulDiv(availA, p.wideWeightBps, 10_000);
            uint256 wideB = FullMath.mulDiv(availB, p.wideWeightBps, 10_000);

            uint256 usedWA;
            uint256 usedWB;
            if (s.wLower != s.wUpper) {
                (usedWA, usedWB) = _mintRange(s, s.wLower, s.wUpper, wideA, wideB, sqrtPriceX96);
            }
            remA = availA - usedWA;
            remB = availB - usedWB;
        }

        {
            uint256 usedBA;
            uint256 usedBB;
            if (s.bLower != s.bUpper && (remA > 0 || remB > 0)) {
                (usedBA, usedBB) = _mintRange(s, s.bLower, s.bUpper, remA, remB, sqrtPriceX96);
            }

            uint256 limA = remA - usedBA;
            uint256 limB = remB - usedBB;
            if (s.lLower != s.lUpper && (limA > 0 || limB > 0)) {
                _mintRange(s, s.lLower, s.lUpper, limA, limB, sqrtPriceX96);
            }
        }
    }

    function _mintRange(ALMState storage s, int24 lower, int24 upper, uint256 availA, uint256 availB, uint160 sqrtPriceX96)
        private
        returns (uint256 usedA, uint256 usedB)
    {
        uint128 liq = EngineRanges.maxLiquidityFromTokens(lower, upper, availA, availB, sqrtPriceX96);
        if (liq == 0) return (0, 0);
        (usedA, usedB) = s.uniPool.mint(address(this), lower, upper, liq, "");
    }

    function _executeSwap(ALMState storage s, SwapInstruction calldata ix) private {
        uint256 balBefore;
        if (ix.sellA) {
            balBefore = s.tokenB.balanceOf(address(this));
            s.tokenA.forceApprove(ix.router, ix.sellAmount);
        } else {
            balBefore = s.tokenA.balanceOf(address(this));
            s.tokenB.forceApprove(ix.router, ix.sellAmount);
        }

        (bool success,) = ix.router.call(ix.routerPayload);
        if (!success) revert SwapFailed();

        if (ix.sellA) {
            s.tokenA.forceApprove(ix.router, 0);
        } else {
            s.tokenB.forceApprove(ix.router, 0);
        }

        uint256 received;
        if (ix.sellA) {
            received = s.tokenB.balanceOf(address(this)) - balBefore;
        } else {
            received = s.tokenA.balanceOf(address(this)) - balBefore;
        }
        if (received < ix.minReceived) revert SlippageSwap();
    }

    function _checkTwapDeviation(ALMState storage s) private view {
        uint32 twapWindow = s.config.twapWindowSeconds();
        if (twapWindow == 0) return;

        (, int24 spotTick,,,,,) = s.uniPool.slot0();

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapWindow;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = s.uniPool.observe(secondsAgos);

        int56 twapDelta = tickCumulatives[1] - tickCumulatives[0];
        int24 twap = int24(twapDelta / int56(uint56(twapWindow)));
        if (twapDelta < 0 && (twapDelta % int56(uint56(twapWindow)) != 0)) twap--;

        int24 deviation = spotTick - twap;
        if (deviation < 0) deviation = -deviation;

        int24 maxDeviation = s.config.maxTwapDeviationTicks();
        if (deviation > maxDeviation) revert TwapDeviation();
    }
}
