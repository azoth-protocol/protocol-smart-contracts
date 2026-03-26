// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

interface IPythia {
    struct OracleConfig {
        address feed;
        uint8 feedDecimals;
        uint256 heartbeat;
        uint8 tokenDecimals;
    }

    function getPrice(address token) external view returns (uint256);
    function getValueUSD(address token, uint256 amount) external view returns (uint256);
    function setOracle(address token, address feed, uint256 heartbeat, uint8 tokenDecimals) external;

    event OracleSet(address indexed token, address indexed feed, uint256 heartbeat);
}
