// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { TickMath } from "@uniswap/v3-core/contracts/libraries/TickMath.sol";

/// @notice Simulates real trading volume on a Uniswap V3 pool to generate fees.
contract SwapHelper {
    using SafeERC20 for IERC20;

    IUniswapV3Pool public pool;
    IERC20 public token0;
    IERC20 public token1;

    constructor(address _pool) {
        pool = IUniswapV3Pool(_pool);
        token0 = IERC20(pool.token0());
        token1 = IERC20(pool.token1());
    }

    /// @notice Swap token0 → token1 (e.g., WETH → USDC)
    function swap0For1(uint256 amountIn) external returns (int256 amount0, int256 amount1) {
        token0.safeTransferFrom(msg.sender, address(this), amountIn);
        (amount0, amount1) = pool.swap(
            msg.sender,
            true, // zeroForOne
            int256(amountIn),
            TickMath.MIN_SQRT_RATIO + 1, // price limit
            ""
        );
    }

    /// @notice Swap token1 → token0 (e.g., USDC → WETH)
    function swap1For0(uint256 amountIn) external returns (int256 amount0, int256 amount1) {
        token1.safeTransferFrom(msg.sender, address(this), amountIn);
        (amount0, amount1) = pool.swap(
            msg.sender,
            false, // oneForZero
            int256(amountIn),
            TickMath.MAX_SQRT_RATIO - 1, // price limit
            ""
        );
    }

    /// @notice Uniswap V3 swap callback — pays the pool
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(msg.sender == address(pool), "Not pool");
        if (amount0Delta > 0) token0.safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) token1.safeTransfer(msg.sender, uint256(amount1Delta));
    }
}
