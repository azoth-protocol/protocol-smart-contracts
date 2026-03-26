// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface ITransmuter {
    struct ALMStorage {
        IUniswapV3Pool pool;
        IERC20 token0;
        IERC20 token1;
        int24 tickSpacing;
        int24 maxTick;
        // Position ticks
        int24 wideLower;
        int24 wideUpper;
        int24 baseLower;
        int24 baseUpper;
        int24 limitLower;
        int24 limitUpper;
        // Rebalance state
        int24 lastTick;
        uint40 lastTimestamp;
        // Config
        uint24 wideRangeWeight;
        int24 wideThreshold;
        int24 baseThreshold;
        int24 limitThreshold;
        uint32 period;
        int24 maxTwapDeviation;
        uint32 twapDuration;
        // Fee split
        uint24 cdpFeeShare;
        address cdp;
        // Access
        address owner;
        address vault;
        address keeper;
        // Cap
        uint256 maxTotalSupply;
    }

    struct ExternalRebalanceParams {
        bool isZeroForOne;
        uint256 sentAmount;
        address swapper;
        bytes payload;
        uint256 minRebalanceOut;
    }

    function deposit(uint256 amount0Desired, uint256 amount1Desired, uint256 amount0Min, uint256 amount1Min, address to)
        external
        returns (uint256 shares, uint256 amount0, uint256 amount1);

    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to) external returns (uint256 amount0, uint256 amount1);

    function rebalance() external;
    function activeRebalance(ExternalRebalanceParams memory swapParams) external;
    function getTotalAmounts() external view returns (uint256 total0, uint256 total1);
    function getBalance0() external view returns (uint256);
    function getBalance1() external view returns (uint256);
    function getPositions() external view returns (int24[2][3] memory);
    function pool() external view returns (IUniswapV3Pool);
    function token0() external view returns (address);
    function token1() external view returns (address);

    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, uint256 totalAmount0, uint256 totalAmount1, uint256 totalSupply);
    event FeesDistributed(uint256 cdpFees0, uint256 cdpFees1, uint256 compounded0, uint256 compounded1);
}
