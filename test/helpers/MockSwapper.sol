// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Mock DEX aggregator for active rebalance tests.
///         Pulls tokenIn from caller via approval, sends tokenOut from its own balance.
///         Must be pre-funded with output tokens before use.
contract MockSwapper {
    using SafeERC20 for IERC20;

    /// @notice Swap tokenIn for tokenOut. Pulls `amountIn` from msg.sender, sends `amountOut` back.
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut) external {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
    }
}
