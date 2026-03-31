// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { IAthanor } from "./IAthanor.sol";

/// @title IQuintessence — Periphery router interface for all Azoth leveraged pools.
interface IQuintessence {
    // ─── Structs ───

    struct PoolInfo {
        address vault; // Athanor proxy
        bool active;
    }

    // ─── Events ───

    event PoolRegistered(uint256 indexed poolId, address indexed vault);
    event PoolDeactivated(uint256 indexed poolId);

    // ─── Admin ───

    function registerPool(address vault) external returns (uint256 poolId);
    function deactivatePool(uint256 poolId) external;

    // ─── Deposit / Mint ───

    function deposit(uint256 poolId, uint256 assets, address receiver) external returns (uint256 shares);
    function mint(uint256 poolId, uint256 shares, address receiver) external returns (uint256 assets);

    // ─── Withdraw / Redeem ───

    function redeem(uint256 poolId, uint256 shares, address receiver) external returns (uint256 assets);
    function withdraw(uint256 poolId, uint256 assets, address receiver) external returns (uint256 shares);
    function withdrawWithSwap(
        uint256 poolId,
        uint256 shares,
        uint256 slippageBps,
        address swapper,
        bytes calldata debtCoverPayload,
        bytes calldata residualSwapPayload,
        address receiver
    ) external returns (uint256 volatileReceived);

    // ─── CR Management ───

    function addCollateral(uint256 poolId, uint256 volatileAmount, uint256 stableAmount) external returns (uint256 shares);
    function repayDebt(uint256 poolId, uint256 stableAmount) external returns (uint256 shares);

    // ─── Views ───

    function getPool(uint256 poolId) external view returns (PoolInfo memory);
    function poolAsset(uint256 poolId) external view returns (address);
    function poolStable(uint256 poolId) external view returns (address);
    function previewDeposit(uint256 poolId, uint256 assets) external view returns (uint256);
    function previewRedeem(uint256 poolId, uint256 shares) external view returns (uint256);
    function getCollateralRatio(uint256 poolId) external view returns (uint256);
    function getUserPosition(uint256 poolId, address user) external view returns (IAthanor.UserPosition memory);
    function poolCount() external view returns (uint256);
}
