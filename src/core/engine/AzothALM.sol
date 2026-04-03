// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC20Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { ReentrancyGuardUpgradeable } from "../../utils/ReentrancyGuardUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IUniswapV3MintCallback } from "@uniswap/v3-core/contracts/interfaces/callback/IUniswapV3MintCallback.sol";
import { FullMath } from "@uniswap/v3-core/contracts/libraries/FullMath.sol";
import { IAzothConfig } from "../../interfaces/IAzothConfig.sol";
import { IAzothALM } from "../../interfaces/IAzothALM.sol";
import { EngineRebalancer } from "./libs/EngineRebalancer.sol";
import { EngineRanges } from "./libs/EngineRanges.sol";

contract AzothALM is Initializable, ERC20Upgradeable, ReentrancyGuardUpgradeable, UUPSUpgradeable, PausableUpgradeable, IUniswapV3MintCallback, IAzothALM {
    using SafeERC20 for IERC20;

    // ─── Custom Errors ──────────────────────────────────────────
    error NotAdmin();
    error NotKeeper();
    error NotCDP();
    error NotGuardian();
    error NotPool();
    error ZeroAmounts();
    error ZeroRecipient();
    error InsufficientSeed();
    error EmptyVault();
    error ZeroMint();
    error SupplyCapExceeded();
    error SlippageA();
    error SlippageB();
    error ZeroBurn();
    error InsufficientBalance();
    error ZeroDest();

    // ─── Constants ──────────────────────────────────────────────
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // ─── Storage ────────────────────────────────────────────────
    IAzothConfig public config;
    bytes32 public poolId;

    IUniswapV3Pool public uniPool;
    IERC20 public tokenA; // volatile (WETH)
    IERC20 public tokenB; // stable   (USDC)
    uint8 public decimalsA;
    uint8 public decimalsB;
    int24 public maxUsableTick;

    // Active range boundaries
    int24 public wLower;
    int24 public wUpper;
    int24 public bLower;
    int24 public bUpper;
    int24 public lLower;
    int24 public lUpper;

    // Rebalance tracking
    int24 public anchorTick;
    uint48 public lastRebalanceAt;

    // Accrued fee buckets
    uint128 public treasuryOwedA;
    uint128 public treasuryOwedB;
    uint128 public cdpOwedA;
    uint128 public cdpOwedB;

    // Caps
    uint256 public supplyCap;
    uint256 public seedLock;

    uint256[24] private __gap;

    // ─── Library State ──────────────────────────────────────────
    bytes32 private constant ALM_STATE_SLOT = keccak256("azoth.alm.state");

    function _almState() private pure returns (EngineRebalancer.ALMState storage s) {
        bytes32 slot = ALM_STATE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    function _syncToLib() private {
        EngineRebalancer.ALMState storage s = _almState();
        s.config = config;
        s.poolId = poolId;
        s.uniPool = uniPool;
        s.tokenA = tokenA;
        s.tokenB = tokenB;
        s.decimalsA = decimalsA;
        s.decimalsB = decimalsB;
        s.maxUsableTick = maxUsableTick;
        s.wLower = wLower;
        s.wUpper = wUpper;
        s.bLower = bLower;
        s.bUpper = bUpper;
        s.lLower = lLower;
        s.lUpper = lUpper;
        s.anchorTick = anchorTick;
        s.lastRebalanceAt = lastRebalanceAt;
        s.treasuryOwedA = treasuryOwedA;
        s.treasuryOwedB = treasuryOwedB;
        s.cdpOwedA = cdpOwedA;
        s.cdpOwedB = cdpOwedB;
        s.supplyCap = supplyCap;
    }

    function _syncFromLib() private {
        EngineRebalancer.ALMState storage s = _almState();
        wLower = s.wLower;
        wUpper = s.wUpper;
        bLower = s.bLower;
        bUpper = s.bUpper;
        lLower = s.lLower;
        lUpper = s.lUpper;
        anchorTick = s.anchorTick;
        lastRebalanceAt = s.lastRebalanceAt;
        treasuryOwedA = s.treasuryOwedA;
        treasuryOwedB = s.treasuryOwedB;
        cdpOwedA = s.cdpOwedA;
        cdpOwedB = s.cdpOwedB;
    }

    // ─── Init / Upgrade ─────────────────────────────────────────

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _config, bytes32 _poolId, string calldata _name, string calldata _symbol) external initializer {
        __ERC20_init(_name, _symbol);
        __Pausable_init();
        __ReentrancyGuard_init();

        config = IAzothConfig(_config);
        poolId = _poolId;

        IAzothConfig.PoolEntry memory p = IAzothConfig(_config).getPool(_poolId);
        uniPool = IUniswapV3Pool(p.uniPool);
        tokenA = IERC20(p.volatile);
        tokenB = IERC20(p.stable);
        decimalsA = p.decimalsVolatile;
        decimalsB = p.decimalsStable;

        int24 ts = p.tickSpacing;
        maxUsableTick = (int24(887272) / ts) * ts;

        // Seed lock = 10^(maxDec - 6): 1e12 for 18-dec tokens, 1 for 6-dec tokens
        // Small enough to not impact normal deposits, large enough to prevent inflation attacks
        uint8 maxDec = p.decimalsVolatile > p.decimalsStable ? p.decimalsVolatile : p.decimalsStable;
        seedLock = maxDec > 6 ? 10 ** (maxDec - 6) : 1;
    }

    function _authorizeUpgrade(address) internal view override {
        if (msg.sender != config.treasury()) revert NotAdmin();
    }

    // ─── Modifiers ──────────────────────────────────────────────
    modifier onlyKeeper() {
        if (!config.keeper(msg.sender)) revert NotKeeper();
        _;
    }

    modifier onlyCDP() {
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        if (msg.sender != p.lending) revert NotCDP();
        _;
    }

    modifier onlyAdmin() {
        if (msg.sender != config.hub() && msg.sender != config.treasury()) revert NotAdmin();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != config.treasury()) revert NotGuardian();
        _;
    }

    // ─── Liquidity Operations ───────────────────────────────────

    function addLiquidity(uint256 maxA, uint256 maxB, uint256 minA, uint256 minB, address recipient)
        external
        override
        nonReentrant
        whenNotPaused
        returns (uint256 minted, uint256 usedA, uint256 usedB)
    {
        if (maxA == 0 && maxB == 0) revert ZeroAmounts();
        if (recipient == address(0)) revert ZeroRecipient();

        _syncToLib();
        EngineRebalancer.ALMState storage s = _almState();

        EngineRebalancer.pokeAll(s);

        uint256 supply = totalSupply();

        if (supply == 0) {
            usedA = maxA;
            usedB = maxB;
            if (usedA > 0) tokenA.safeTransferFrom(msg.sender, address(this), usedA);
            if (usedB > 0) tokenB.safeTransferFrom(msg.sender, address(this), usedB);

            minted = usedA > usedB ? usedA : usedB;
            if (minted <= seedLock) revert InsufficientSeed();

            _mint(DEAD, seedLock);
            unchecked {
                minted = minted - seedLock;
            }
            _mint(recipient, minted);
        } else {
            (uint256 totalA, uint256 totalB) = EngineRebalancer.totalHoldings(s);
            if (totalA == 0 && totalB == 0) revert EmptyVault();

            if (totalA == 0) {
                usedB = maxB;
                usedA = 0;
                minted = FullMath.mulDiv(supply, usedB, totalB);
            } else if (totalB == 0) {
                usedA = maxA;
                usedB = 0;
                minted = FullMath.mulDiv(supply, usedA, totalA);
            } else {
                uint256 requiredB = FullMath.mulDiv(maxA, totalB, totalA);
                if (requiredB <= maxB) {
                    usedA = maxA;
                    usedB = requiredB;
                } else {
                    usedB = maxB;
                    usedA = FullMath.mulDiv(maxB, totalA, totalB);
                }
                uint256 mintedA = FullMath.mulDiv(supply, usedA, totalA);
                uint256 mintedB = FullMath.mulDiv(supply, usedB, totalB);
                minted = mintedA < mintedB ? mintedA : mintedB;
            }

            if (minted == 0) revert ZeroMint();

            if (usedA > 0) tokenA.safeTransferFrom(msg.sender, address(this), usedA);
            if (usedB > 0) tokenB.safeTransferFrom(msg.sender, address(this), usedB);

            _mint(recipient, minted);
        }

        if (s.wLower == 0 && s.wUpper == 0) {
            (, int24 tick,,,,,) = uniPool.slot0();
            EngineRebalancer.buildAndSetRanges(s, tick);
        }

        EngineRebalancer.deployAll(s);
        _syncFromLib();

        if (supplyCap > 0) {
            if (totalSupply() > supplyCap) revert SupplyCapExceeded();
        }

        if (usedA < minA) revert SlippageA();
        if (usedB < minB) revert SlippageB();

        emit LiquidityAdded(msg.sender, recipient, minted, usedA, usedB);
    }

    function removeLiquidity(uint256 burnAmount, uint256 minA, uint256 minB, address recipient)
        external
        override
        nonReentrant
        returns (uint256 gotA, uint256 gotB)
    {
        if (burnAmount == 0) revert ZeroBurn();
        if (balanceOf(msg.sender) < burnAmount) revert InsufficientBalance();
        if (recipient == address(0)) revert ZeroRecipient();

        (gotA, gotB) = _computeRemoval(burnAmount);

        if (gotA < minA) revert SlippageA();
        if (gotB < minB) revert SlippageB();

        _burn(msg.sender, burnAmount);

        if (gotA > 0) tokenA.safeTransfer(recipient, gotA);
        if (gotB > 0) tokenB.safeTransfer(recipient, gotB);

        emit LiquidityRemoved(msg.sender, recipient, burnAmount, gotA, gotB);
    }

    function _computeRemoval(uint256 burnAmount) private returns (uint256 gotA, uint256 gotB) {
        _syncToLib();
        EngineRebalancer.ALMState storage s = _almState();
        uint256 supply = totalSupply();

        {
            (uint256 idleA, uint256 idleB) = EngineRebalancer.idleBalances(s);
            gotA = FullMath.mulDiv(idleA, burnAmount, supply);
            gotB = FullMath.mulDiv(idleB, burnAmount, supply);
        }

        {
            (uint256 posA, uint256 posB, uint256 feesA, uint256 feesB) = EngineRebalancer.withdrawProportional(s, burnAmount, supply);
            EngineRebalancer.splitFees(s, feesA, feesB);
            _syncFromLib();

            uint256 feeShareSum = uint256(config.cdpFeeShareBps()) + config.protocolFeeShareBps();
            unchecked {
                gotA += posA + FullMath.mulDiv(feesA - FullMath.mulDiv(feesA, feeShareSum, 10_000), burnAmount, supply);
                gotB += posB + FullMath.mulDiv(feesB - FullMath.mulDiv(feesB, feeShareSum, 10_000), burnAmount, supply);
            }
        }
    }

    // ─── Rebalance ──────────────────────────────────────────────

    function executeRebalance() external override nonReentrant onlyKeeper {
        _syncToLib();
        EngineRebalancer.executeRebalance(_almState());
        _syncFromLib();

        (, int24 tick,,,,,) = uniPool.slot0();
        emit RangesUpdated(tick, wLower, wUpper, bLower, bUpper, lLower, lUpper);
        emit RebalanceExecuted(tick, tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)), totalSupply(), false);
    }

    function executeSwapRebalance(EngineRebalancer.SwapInstruction calldata instruction) external override nonReentrant onlyKeeper {
        _syncToLib();
        EngineRebalancer.executeSwapRebalance(_almState(), instruction);
        _syncFromLib();

        (, int24 tick,,,,,) = uniPool.slot0();
        emit RangesUpdated(tick, wLower, wUpper, bLower, bUpper, lLower, lUpper);
        emit RebalanceExecuted(tick, tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)), totalSupply(), true);
    }

    // ─── Fee Collection ─────────────────────────────────────────

    function drainCdpFees() external override onlyCDP returns (uint256 feeA, uint256 feeB) {
        feeA = cdpOwedA;
        feeB = cdpOwedB;
        cdpOwedA = 0;
        cdpOwedB = 0;
        if (feeA > 0) tokenA.safeTransfer(msg.sender, feeA);
        if (feeB > 0) tokenB.safeTransfer(msg.sender, feeB);
        emit CdpFeesDrained(feeA, feeB);
    }

    function drainTreasuryFees(address dest) external override onlyAdmin returns (uint256 feeA, uint256 feeB) {
        if (dest == address(0)) revert ZeroDest();
        feeA = treasuryOwedA;
        feeB = treasuryOwedB;
        treasuryOwedA = 0;
        treasuryOwedB = 0;
        if (feeA > 0) tokenA.safeTransfer(dest, feeA);
        if (feeB > 0) tokenB.safeTransfer(dest, feeB);
        emit TreasuryFeesDrained(dest, feeA, feeB);
    }

    // ─── Emergency ──────────────────────────────────────────────

    function emergencyExitPool() external override onlyGuardian {
        _syncToLib();
        EngineRebalancer.ALMState storage s = _almState();

        (,, uint256 feesA, uint256 feesB) = EngineRebalancer.drainAll(s);
        EngineRebalancer.splitFees(s, feesA, feesB);
        _syncFromLib();

        wLower = 0;
        wUpper = 0;
        bLower = 0;
        bUpper = 0;
        lLower = 0;
        lUpper = 0;

        emit EmergencyExit(tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)));
    }

    // ─── Uniswap Callback ───────────────────────────────────────

    function uniswapV3MintCallback(uint256 owed0, uint256 owed1, bytes calldata) external override {
        if (msg.sender != address(uniPool)) revert NotPool();
        if (owed0 > 0) tokenA.safeTransfer(msg.sender, owed0);
        if (owed1 > 0) tokenB.safeTransfer(msg.sender, owed1);
    }

    // ─── Read ───────────────────────────────────────────────────

    function readSlots(bytes32[] calldata slots) external view override returns (bytes32[] memory results) {
        results = new bytes32[](slots.length);
        for (uint256 i; i < slots.length; ++i) {
            bytes32 slot = slots[i];
            bytes32 val;
            assembly {
                val := sload(slot)
            }
            results[i] = val;
        }
    }

    function totalHoldings() external view returns (uint256 totalA, uint256 totalB) {
        (uint256 wA, uint256 wB) = _rangeTokensView(wLower, wUpper);
        (uint256 bA, uint256 bB) = _rangeTokensView(bLower, bUpper);
        (uint256 lA, uint256 lB) = _rangeTokensView(lLower, lUpper);

        uint256 balA = tokenA.balanceOf(address(this));
        uint256 balB = tokenB.balanceOf(address(this));
        uint256 reservedA = uint256(treasuryOwedA) + uint256(cdpOwedA);
        uint256 reservedB = uint256(treasuryOwedB) + uint256(cdpOwedB);

        uint256 idleA = balA > reservedA ? balA - reservedA : 0;
        uint256 idleB = balB > reservedB ? balB - reservedB : 0;

        totalA = wA + bA + lA + idleA;
        totalB = wB + bB + lB + idleB;
    }

    /// @notice Total holdings including the vault's share of unclaimed Uniswap V3 fees.
    ///         Excludes the CDP and treasury fee portions. Used for accurate ALM token pricing.
    function totalHoldingsWithFees() external view override returns (uint256 totalA, uint256 totalB) {
        (totalA, totalB) = this.totalHoldings();

        // Compute gross unclaimed fees across all ranges
        uint256 grossFeeA;
        uint256 grossFeeB;
        if (wLower != wUpper) {
            (uint128 fA, uint128 fB) = EngineRanges.pendingFees(uniPool, address(this), wLower, wUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }
        if (bLower != bUpper) {
            (uint128 fA, uint128 fB) = EngineRanges.pendingFees(uniPool, address(this), bLower, bUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }
        if (lLower != lUpper) {
            (uint128 fA, uint128 fB) = EngineRanges.pendingFees(uniPool, address(this), lLower, lUpper);
            grossFeeA += uint256(fA);
            grossFeeB += uint256(fB);
        }

        // Only add the vault's share (gross minus CDP + treasury portions)
        uint256 deductBps = uint256(config.cdpFeeShareBps()) + uint256(config.protocolFeeShareBps());
        uint256 vaultBps = 10000 - deductBps;
        totalA += grossFeeA * vaultBps / 10000;
        totalB += grossFeeB * vaultBps / 10000;
    }

    function _rangeTokensView(int24 lower, int24 upper) private view returns (uint256 amountA, uint256 amountB) {
        if (lower == upper) return (0, 0);
        bytes32 key = keccak256(abi.encodePacked(address(this), lower, upper));
        (uint128 liquidity,,,,) = uniPool.positions(key);
        if (liquidity == 0) return (0, 0);
        (amountA, amountB) = EngineRanges.positionTokens(uniPool, lower, upper, liquidity, false);
    }

    // ─── Pause ──────────────────────────────────────────────────

    function pause() external onlyGuardian {
        _pause();
    }

    function unpause() external onlyAdmin {
        _unpause();
    }
}
