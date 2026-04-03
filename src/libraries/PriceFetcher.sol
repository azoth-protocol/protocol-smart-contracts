// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IUniswapV3Pool } from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";

interface AggregatorV3Interface {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function decimals() external view returns (uint8);
}

library PriceFetcher {
    // ─── Custom Errors ──────────────────────────────────────────
    error NegativePrice();
    error StalePrice();

    /// @notice Read USD price from Chainlink feed, normalized to WAD (18 dec)
    function readUSD(address feed) internal view returns (uint256 priceWAD) {
        (, int256 answer,, uint256 updatedAt,) = AggregatorV3Interface(feed).latestRoundData();
        if (answer <= 0) revert NegativePrice();
        if (updatedAt == 0 || block.timestamp - updatedAt >= 86_400) revert StalePrice();

        uint8 feedDecimals = AggregatorV3Interface(feed).decimals();
        if (feedDecimals <= 18) {
            priceWAD = uint256(answer) * 10 ** (18 - feedDecimals);
        } else {
            priceWAD = uint256(answer) / 10 ** (feedDecimals - 18);
        }
    }

    /// @notice Compute TWAP tick from Uniswap V3 pool
    function twapTick(IUniswapV3Pool pool, uint32 windowSeconds) internal view returns (int24 tick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = windowSeconds;
        secondsAgos[1] = 0;

        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);

        int56 delta = tickCumulatives[1] - tickCumulatives[0];
        tick = int24(delta / int56(uint56(windowSeconds)));
        if (delta < 0 && (delta % int56(uint56(windowSeconds)) != 0)) tick--;
    }
}
