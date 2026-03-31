// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { SafeERC20, IERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IQuintessence } from "../interfaces/IQuintessence.sol";
import { IAthanor } from "../interfaces/IAthanor.sol";
import { Athanor } from "../vault/Athanor.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";

/// @title Quintessence — Periphery router for all Azoth leveraged ALM pools
/// @notice Single user-facing entry point for deposits, withdrawals, and CR management
///         across any number of registered pools. Works like a Uniswap router: one contract,
///         multiple pools identified by a numeric `poolId`.
///
/// @dev Architecture overview:
///   - Admin: `registerPool(vault)` → assigns a `poolId` (0-based counter).
///   - User:  all calls include a `poolId` that routes to the correct Athanor.
///   - The router is a fund forwarder for deposits (tokens pass through transiently).
///   - Swapper whitelisting is per-vault; the vault owner calls `vault.setAllowedSwapper` directly.
///
/// Approval guide (users approve the router only):
///   deposit / mint                   → approve router for volatile token (e.g. WETH)
///   addCollateral                    → approve router for volatile + stable tokens
///   repayDebt                       → approve router for stable token (e.g. USDC)
///   redeem / withdraw               → approve router for vault ERC-20 shares
///   withdrawWithSwap                → approve router for vault ERC-20 shares
contract Quintessence is IQuintessence, OwnableUpgradeable, PausableUpgradeable, UUPSUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    // ─── State ────────────────────────────────────────────────

    /// @dev Internal pool registry. Use `getPool(poolId)` for external reads.
    mapping(uint256 => PoolInfo) private _pools;

    /// @notice Total number of registered pools (next poolId = poolCount).
    uint256 public poolCount;

    // ─── Constructor ──────────────────────────────────────────

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the router.
    /// @param _owner  Initial contract owner; may register pools and upgrade.
    function initialize(address _owner) external initializer {
        __Ownable_init(_owner);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                         ADMIN
    // ═══════════════════════════════════════════════════════════

    /// @notice Pause all router operations.
    function pause() external onlyOwner {
        _pause();
    }

    /// @notice Unpause the router.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Register an existing, fully configured Athanor as a new pool.
    ///         The vault must already be deployed, initialized, and wired to its ALM and CDP.
    /// @param vault  Deployed Athanor proxy address.
    /// @return poolId  Assigned pool ID (0-based). Emits `PoolRegistered`.
    function registerPool(address vault) external onlyOwner returns (uint256 poolId) {
        if (vault == address(0)) revert AzothErrors.ZeroAddress();
        // Verify vault is a valid Athanor by calling asset() — reverts if not
        Athanor(vault).asset();
        poolId = poolCount++;
        _pools[poolId] = PoolInfo({ vault: vault, active: true });
        emit PoolRegistered(poolId, vault);
    }

    /// @notice Recover tokens accidentally stuck in the router.
    /// @param token  ERC-20 token to sweep.
    /// @param to     Recipient address.
    function sweepToken(address token, address to) external onlyOwner {
        if (to == address(0)) revert AzothErrors.ZeroAddress();
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance > 0) IERC20(token).safeTransfer(to, balance);
    }

    /// @notice Deactivate a pool — prevents new deposits/mints while allowing existing holders to exit.
    ///         Existing positions can still be redeemed or have CR actions performed.
    /// @param poolId  Pool to deactivate. Emits `PoolDeactivated`.
    function deactivatePool(uint256 poolId) external onlyOwner {
        _requirePool(poolId);
        _pools[poolId].active = false;
        emit PoolDeactivated(poolId);
    }

    // ═══════════════════════════════════════════════════════════
    //                     DEPOSIT / MINT
    // ═══════════════════════════════════════════════════════════

    /// @notice Deposit volatile assets into a pool and receive vault shares.
    ///         User approves the router for at least `assets` of the volatile token.
    /// @param poolId    Target pool identifier.
    /// @param assets    Volatile token amount to deposit (native decimals).
    /// @param receiver  Address that receives the minted vault shares.
    /// @return shares   Vault shares minted.
    function deposit(uint256 poolId, uint256 assets, address receiver) external nonReentrant whenNotPaused returns (uint256 shares) {
        PoolInfo memory pool = _requireActivePool(poolId);
        IERC20 volatile = IERC20(Athanor(pool.vault).asset());

        volatile.safeTransferFrom(msg.sender, address(this), assets);
        volatile.forceApprove(pool.vault, assets);
        shares = Athanor(pool.vault).deposit(assets, receiver);
        volatile.forceApprove(pool.vault, 0);
    }

    /// @notice Mint an exact number of vault shares.
    ///         User approves the router for at least `previewMint(shares)` of the volatile token.
    /// @param poolId    Target pool identifier.
    /// @param shares    Exact vault shares to mint.
    /// @param receiver  Address that receives the minted vault shares.
    /// @return assets   Volatile tokens pulled from the user.
    function mint(uint256 poolId, uint256 shares, address receiver) external nonReentrant whenNotPaused returns (uint256 assets) {
        PoolInfo memory pool = _requireActivePool(poolId);
        IERC20 volatile = IERC20(Athanor(pool.vault).asset());

        assets = Athanor(pool.vault).previewMint(shares);
        volatile.safeTransferFrom(msg.sender, address(this), assets);
        volatile.forceApprove(pool.vault, assets);
        uint256 actualAssets = Athanor(pool.vault).mint(shares, receiver);
        volatile.forceApprove(pool.vault, 0);

        // Sweep any dust back to the caller
        uint256 dust = assets - actualAssets;
        if (dust > 0) volatile.safeTransfer(msg.sender, dust);
        assets = actualAssets;
    }

    // ═══════════════════════════════════════════════════════════
    //                   WITHDRAW / REDEEM
    // ═══════════════════════════════════════════════════════════

    /// @notice Redeem vault shares for underlying assets.
    ///         User approves the router for at least `shares` of the vault ERC-20 token.
    ///         The vault burns shares from the user after checking the router's ERC-20 allowance.
    /// @param poolId    Target pool identifier.
    /// @param shares    Vault shares to burn.
    /// @param receiver  Address that receives the redeemed tokens.
    /// @return assets   Volatile tokens (and possibly stable residual) delivered to `receiver`.
    function redeem(uint256 poolId, uint256 shares, address receiver) external nonReentrant returns (uint256 assets) {
        PoolInfo memory pool = _requirePool(poolId);
        // vault.redeem checks _spendAllowance(msg.sender, router, shares) then burns from msg.sender
        assets = Athanor(pool.vault).redeem(shares, receiver, msg.sender);
    }

    /// @notice Withdraw an exact asset amount by burning the required shares.
    ///         User approves the router for the corresponding vault ERC-20 share amount.
    /// @param poolId    Target pool identifier.
    /// @param assets    Volatile token amount to withdraw (native decimals).
    /// @param receiver  Address that receives the tokens.
    /// @return shares   Vault shares burned.
    function withdraw(uint256 poolId, uint256 assets, address receiver) external nonReentrant returns (uint256 shares) {
        PoolInfo memory pool = _requirePool(poolId);
        shares = Athanor(pool.vault).withdraw(assets, receiver, msg.sender);
    }

    /// @notice Redeem shares and receive only volatile tokens via a whitelisted DEX aggregator.
    ///         Stables are swapped to volatile inside the vault before delivery.
    ///         User approves the router for `shares` of the vault ERC-20 token.
    ///         The swapper must be whitelisted on the target vault by the vault owner.
    /// @param poolId              Target pool identifier.
    /// @param shares              Vault shares to burn.
    /// @param slippageBps         Slippage tolerance (max 1000 = 10%).
    /// @param swapper             Whitelisted DEX aggregator address.
    /// @param debtCoverPayload    ABI-encoded calldata for volatile→stable swap (covers remaining debt).
    /// @param residualSwapPayload ABI-encoded calldata for stable→volatile swap (converts leftover stables).
    /// @param receiver            Address to receive the volatile tokens.
    /// @return volatileReceived   Total volatile tokens delivered.
    function withdrawWithSwap(
        uint256 poolId,
        uint256 shares,
        uint256 slippageBps,
        address swapper,
        bytes calldata debtCoverPayload,
        bytes calldata residualSwapPayload,
        address receiver
    ) external nonReentrant returns (uint256 volatileReceived) {
        PoolInfo memory pool = _requirePool(poolId);
        // Router uses _spendAllowance on behalf of the user; no share custody transfer needed
        volatileReceived = Athanor(pool.vault).withdrawWithSwap(shares, slippageBps, swapper, debtCoverPayload, residualSwapPayload, receiver, msg.sender);
    }

    // ═══════════════════════════════════════════════════════════
    //                     CR MANAGEMENT
    // ═══════════════════════════════════════════════════════════

    /// @notice Add collateral (volatile + stable) to improve the pool's collateral ratio.
    ///         Mints vault shares directly to msg.sender. No borrowing — pure collateral addition.
    ///         User approves the router for both tokens. Unused tokens are refunded.
    /// @param poolId          Target pool identifier.
    /// @param volatileAmount  Volatile tokens to add (native decimals). Can be 0.
    /// @param stableAmount    Stable tokens to add (native decimals). Can be 0.
    /// @return shares         Vault shares minted to msg.sender.
    function addCollateral(uint256 poolId, uint256 volatileAmount, uint256 stableAmount) external nonReentrant returns (uint256 shares) {
        PoolInfo memory pool = _requirePool(poolId);
        Athanor vault = Athanor(pool.vault);
        IERC20 volatile = IERC20(vault.asset());
        IERC20 stable = IERC20(vault.stableAsset());

        // Fix #11: snapshot balances before to use delta-based refund
        uint256 vBefore = volatile.balanceOf(address(this));
        uint256 sBefore = stable.balanceOf(address(this));

        if (volatileAmount > 0) {
            volatile.safeTransferFrom(msg.sender, address(this), volatileAmount);
            volatile.forceApprove(pool.vault, volatileAmount);
        }
        if (stableAmount > 0) {
            stable.safeTransferFrom(msg.sender, address(this), stableAmount);
            stable.forceApprove(pool.vault, stableAmount);
        }

        shares = vault.addCollateral(volatileAmount, stableAmount, msg.sender);

        // Refund only the delta (tokens returned by the vault), not pre-existing balance
        uint256 vAfter = volatile.balanceOf(address(this));
        uint256 sAfter = stable.balanceOf(address(this));
        if (vAfter > vBefore) volatile.safeTransfer(msg.sender, vAfter - vBefore);
        if (sAfter > sBefore) stable.safeTransfer(msg.sender, sAfter - sBefore);
    }

    /// @notice Repay pool-level CDP debt with stablecoins to improve the collateral ratio.
    ///         Mints vault shares directly to msg.sender.
    ///         User approves the router for `stableAmount` of the stable token.
    /// @param poolId        Target pool identifier.
    /// @param stableAmount  Stable tokens to repay (native decimals); capped at current debt.
    /// @return shares       Vault shares minted to msg.sender.
    function repayDebt(uint256 poolId, uint256 stableAmount) external nonReentrant returns (uint256 shares) {
        PoolInfo memory pool = _requirePool(poolId);
        IERC20 stable = IERC20(address(Athanor(pool.vault).stableAsset()));

        stable.safeTransferFrom(msg.sender, address(this), stableAmount);
        stable.forceApprove(pool.vault, stableAmount);
        shares = Athanor(pool.vault).repayDebt(stableAmount, msg.sender);

        // Fix #2: Refund any excess stables not consumed (debt was less than stableAmount)
        uint256 leftover = stable.balanceOf(address(this));
        if (leftover > 0) stable.safeTransfer(msg.sender, leftover);
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Returns the pool info struct for a given poolId.
    /// @param poolId  Pool to query.
    function getPool(uint256 poolId) external view returns (PoolInfo memory) {
        return _pools[poolId];
    }

    /// @notice Volatile token address for a pool (e.g. WETH).
    /// @param poolId  Pool to query.
    function poolAsset(uint256 poolId) external view returns (address) {
        return Athanor(_pools[poolId].vault).asset();
    }

    /// @notice Stable token address for a pool (e.g. USDC).
    /// @param poolId  Pool to query.
    function poolStable(uint256 poolId) external view returns (address) {
        return address(Athanor(_pools[poolId].vault).stableAsset());
    }

    /// @notice Preview how many vault shares would be minted for `assets`.
    /// @param poolId  Pool to query.
    /// @param assets  Volatile token amount.
    function previewDeposit(uint256 poolId, uint256 assets) external view returns (uint256) {
        return Athanor(_pools[poolId].vault).previewDeposit(assets);
    }

    /// @notice Preview how many tokens would be received for burning `shares`.
    /// @param poolId  Pool to query.
    /// @param shares  Vault shares to simulate burning.
    function previewRedeem(uint256 poolId, uint256 shares) external view returns (uint256) {
        return Athanor(_pools[poolId].vault).previewRedeem(shares);
    }

    /// @notice Current collateral ratio of the vault's CDP position (WAD).
    /// @param poolId  Pool to query.
    function getCollateralRatio(uint256 poolId) external view returns (uint256) {
        return Athanor(_pools[poolId].vault).getCollateralRatio();
    }

    /// @notice Detailed position snapshot for a user in a specific pool.
    /// @param poolId  Pool to query.
    /// @param user    User address.
    function getUserPosition(uint256 poolId, address user) external view returns (IAthanor.UserPosition memory) {
        return Athanor(_pools[poolId].vault).getUserPosition(user);
    }

    // ═══════════════════════════════════════════════════════════
    //                        INTERNALS
    // ═══════════════════════════════════════════════════════════

    /// @dev Fetch pool info; revert if poolId is out of range.
    function _requirePool(uint256 poolId) internal view returns (PoolInfo memory pool) {
        if (poolId >= poolCount) revert AzothErrors.InvalidPool();
        pool = _pools[poolId];
    }

    /// @dev Same as `_requirePool` but also reverts if the pool is deactivated.
    function _requireActivePool(uint256 poolId) internal view returns (PoolInfo memory pool) {
        pool = _requirePool(poolId);
        if (!pool.active) revert AzothErrors.PoolDeactivated();
    }
}
