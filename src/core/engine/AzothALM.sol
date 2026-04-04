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
import { AzothALMLib } from "./libs/AzothALMLib.sol";
import { PriceFetcher } from "../../libraries/PriceFetcher.sol";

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

    /// @notice Returns the storage pointer to the ALM library state struct
    function _almState() private pure returns (AzothALMLib.ALMState storage s) {
        bytes32 slot = ALM_STATE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @notice Copies contract storage into the library state struct before a library call
    function _syncToLib() private {
        AzothALMLib.ALMState storage s = _almState();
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

    /// @notice Copies mutable fields from the library state struct back to contract storage
    function _syncFromLib() private {
        AzothALMLib.ALMState storage s = _almState();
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

    /// @notice Initializes the ALM proxy with pool config, token pair, and ERC20 metadata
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

        uint8 maxDec = p.decimalsVolatile > p.decimalsStable ? p.decimalsVolatile : p.decimalsStable;
        seedLock = maxDec > 6 ? 10 ** (maxDec - 6) : 1;
    }

    /// @notice Restricts UUPS upgrades to the treasury admin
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

    /// @notice Drains all ranges, splits fees, and rebuilds ranges at current tick
    function _passiveRebalance(AzothALMLib.ALMState storage s) internal {
        if (s.wLower == s.wUpper && s.bLower == s.bUpper && s.lLower == s.lUpper) return;

        (,, uint256 feesA, uint256 feesB) = AzothALMLib.drainAll(s);
        AzothALMLib.splitFees(s, feesA, feesB);

        (, int24 tick,,,,,) = s.uniPool.slot0();
        AzothALMLib.buildAndSetRanges(s, tick);
    }

    /// @notice Deposits tokenA/tokenB, mints ALM shares proportional to pool value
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
        AzothALMLib.ALMState storage s = _almState();

        _passiveRebalance(s);

        uint256 supply = totalSupply();

        if (supply == 0) {
            usedA = maxA;
            usedB = maxB;
            if (usedA > 0) tokenA.safeTransferFrom(msg.sender, address(this), usedA);
            if (usedB > 0) tokenB.safeTransferFrom(msg.sender, address(this), usedB);

            // Price ALM token at $1: mint tokens = total USD value (18 decimals).
            // Convert tokenA to tokenB units via pool price, add tokenB, scale to 18 dec.
            (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();
            uint256 valueInB = AzothALMLib.toValueB(usedA, sqrtPriceX96) + usedB;
            // valueInB is in tokenB decimals (e.g. 6 for USDC). Scale to 18 dec.
            minted = valueInB * (10 ** (18 - decimalsB));
            if (minted <= seedLock) revert InsufficientSeed();

            _mint(DEAD, seedLock);
            unchecked {
                minted = minted - seedLock;
            }
            _mint(recipient, minted);
        } else {
            (uint256 totalA, uint256 totalB) = AzothALMLib.totalHoldings(s);
            if (totalA == 0 && totalB == 0) revert EmptyVault();

            (uint160 sqrtPriceX96,,,,,,) = uniPool.slot0();

            if (msg.sender == config.getPool(poolId).vault) {
                usedA = maxA;
                usedB = maxB;
            } else {
                uint256 requiredB = AzothALMLib.toValueB(maxA, sqrtPriceX96);
                if (requiredB <= maxB) {
                    usedA = maxA;
                    usedB = requiredB;
                } else {
                    usedB = maxB;
                    usedA = FullMath.mulDiv(FullMath.mulDiv(maxB, 1 << 96, uint256(sqrtPriceX96)), 1 << 96, uint256(sqrtPriceX96));
                }
            }

            uint256 totalValue = AzothALMLib.toValueB(totalA, sqrtPriceX96) + totalB;
            uint256 depositValue = AzothALMLib.toValueB(usedA, sqrtPriceX96) + usedB;
            minted = FullMath.mulDiv(supply, depositValue, totalValue);

            if (minted == 0) revert ZeroMint();

            if (usedA > 0) tokenA.safeTransferFrom(msg.sender, address(this), usedA);
            if (usedB > 0) tokenB.safeTransferFrom(msg.sender, address(this), usedB);

            _mint(recipient, minted);
        }

        if (s.wLower == 0 && s.wUpper == 0) {
            (, int24 tick,,,,,) = uniPool.slot0();
            AzothALMLib.buildAndSetRanges(s, tick);
        }

        AzothALMLib.deployAll(s);
        _syncFromLib();

        if (supplyCap > 0) {
            if (totalSupply() > supplyCap) revert SupplyCapExceeded();
        }

        if (usedA < minA) revert SlippageA();
        if (usedB < minB) revert SlippageB();

        emit LiquidityAdded(msg.sender, recipient, minted, usedA, usedB);
    }

    /// @notice Burns ALM shares and returns proportional tokenA/tokenB to the recipient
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

    /// @notice Withdraws proportional liquidity from all ranges and computes token amounts owed
    function _computeRemoval(uint256 burnAmount) private returns (uint256 gotA, uint256 gotB) {
        _syncToLib();
        uint256 feeShareSum = uint256(config.cdpFeeShareBps()) + config.protocolFeeShareBps();
        (gotA, gotB) = AzothALMLib.computeRemoval(_almState(), burnAmount, totalSupply(), feeShareSum);
        _syncFromLib();
    }

    // ─── Rebalance ──────────────────────────────────────────────

    /// @notice Keeper-only: rebalances all ranges around the current tick
    function executeRebalance() external override nonReentrant onlyKeeper {
        _syncToLib();
        AzothALMLib.executeRebalance(_almState());
        _syncFromLib();

        (, int24 tick,,,,,) = uniPool.slot0();
        emit RangesUpdated(tick, wLower, wUpper, bLower, bUpper, lLower, lUpper);
        emit RebalanceExecuted(tick, tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)), totalSupply(), false);
    }

    /// @notice Keeper-only: swaps tokens via an external router then rebalances all ranges
    function executeSwapRebalance(AzothALMLib.SwapInstruction calldata instruction) external override nonReentrant onlyKeeper {
        _syncToLib();
        AzothALMLib.executeSwapRebalance(_almState(), instruction);
        _syncFromLib();

        (, int24 tick,,,,,) = uniPool.slot0();
        emit RangesUpdated(tick, wLower, wUpper, bLower, bUpper, lLower, lUpper);
        emit RebalanceExecuted(tick, tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)), totalSupply(), true);
    }

    // ─── Fee Collection ─────────────────────────────────────────

    /// @notice Transfers accrued CDP fee share to the lending contract
    function drainCdpFees() external override onlyCDP returns (uint256 feeA, uint256 feeB) {
        feeA = cdpOwedA;
        feeB = cdpOwedB;
        cdpOwedA = 0;
        cdpOwedB = 0;
        if (feeA > 0) tokenA.safeTransfer(msg.sender, feeA);
        if (feeB > 0) tokenB.safeTransfer(msg.sender, feeB);
        emit CdpFeesDrained(feeA, feeB);
    }

    /// @notice Transfers accrued protocol fee share to a destination address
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

    /// @notice Guardian-only: withdraws all liquidity from Uniswap and zeroes range boundaries
    function emergencyExitPool() external override onlyGuardian {
        _syncToLib();
        AzothALMLib.ALMState storage s = _almState();

        (,, uint256 feesA, uint256 feesB) = AzothALMLib.drainAll(s);
        AzothALMLib.splitFees(s, feesA, feesB);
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

    /// @notice Callback from Uniswap pool during mint; transfers owed tokens to the pool
    function uniswapV3MintCallback(uint256 owed0, uint256 owed1, bytes calldata) external override {
        if (msg.sender != address(uniPool)) revert NotPool();
        if (owed0 > 0) tokenA.safeTransfer(msg.sender, owed0);
        if (owed1 > 0) tokenB.safeTransfer(msg.sender, owed1);
    }

    // ─── Read ───────────────────────────────────────────────────

    /// @notice Reads raw storage slots for off-chain introspection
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

    /// @notice Returns total tokenA and tokenB held across all ranges plus idle balances
    function totalHoldings() external view returns (uint256 totalA, uint256 totalB) {
        (uint256 wA, uint256 wB) = AzothALMLib.rangeTokensView(uniPool, wLower, wUpper);
        (uint256 bA, uint256 bB) = AzothALMLib.rangeTokensView(uniPool, bLower, bUpper);
        (uint256 lA, uint256 lB) = AzothALMLib.rangeTokensView(uniPool, lLower, lUpper);

        uint256 reservedA = uint256(treasuryOwedA) + uint256(cdpOwedA);
        uint256 reservedB = uint256(treasuryOwedB) + uint256(cdpOwedB);
        (uint256 idleA, uint256 idleB) = AzothALMLib.idleBalancesView(tokenA, tokenB, reservedA, reservedB);

        totalA = wA + bA + lA + idleA;
        totalB = wB + bB + lB + idleB;
    }

    /// @notice Returns total holdings including the vault's share of uncollected fees
    function totalHoldingsWithFees() external view override returns (uint256 totalA, uint256 totalB) {
        (totalA, totalB) = this.totalHoldings();

        (uint256 grossFeeA, uint256 grossFeeB) = AzothALMLib.grossPendingFees(uniPool, address(this), wLower, wUpper, bLower, bUpper, lLower, lUpper);

        (totalA, totalB) = AzothALMLib.applyVaultFeeShare(totalA, totalB, grossFeeA, grossFeeB, config.cdpFeeShareBps(), config.protocolFeeShareBps());
    }

    /// @notice Returns CDP's share of uncollected V3 fees, valued in stable token units
    function cdpPendingFeesInStable() external view override returns (uint256 valueInStable) {
        (uint256 grossFeeA, uint256 grossFeeB) = AzothALMLib.grossPendingFees(uniPool, address(this), wLower, wUpper, bLower, bUpper, lLower, lUpper);
        uint16 cdpBps = config.cdpFeeShareBps();
        uint256 cdpFeeA = grossFeeA * cdpBps / 10_000;
        uint256 cdpFeeB = grossFeeB * cdpBps / 10_000;

        // Convert volatile fees (tokenA) to stable using oracle prices
        IAzothConfig.PoolEntry memory p = config.getPool(poolId);
        uint256 volPrice = PriceFetcher.readUSD(p.feedVolatile);
        uint256 stabPrice = PriceFetcher.readUSD(p.feedStable);

        // cdpFeeA is in volatile decimals (18), convert to USD then to stable decimals
        // volPrice and stabPrice are WAD (18 dec)
        uint256 feeAinUSD = cdpFeeA * volPrice / (10 ** p.decimalsVolatile);
        uint256 feeAinStable = feeAinUSD * (10 ** p.decimalsStable) / stabPrice;

        valueInStable = feeAinStable + cdpFeeB;
    }

    // ─── Pause ──────────────────────────────────────────────────

    /// @notice Guardian-only: pauses deposits
    function pause() external onlyGuardian {
        _pause();
    }

    /// @notice Admin-only: unpauses deposits
    function unpause() external onlyAdmin {
        _unpause();
    }
}
