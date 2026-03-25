// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IAzothOracle } from "./interfaces/IAzothOracle.sol";
import { AzothErrors } from "./libraries/AzothErrors.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title AzothOracle
/// @notice Wraps Chainlink-compatible oracles. Normalizes all prices to 18-decimal WAD.
contract AzothOracle is IAzothOracle, OwnableUpgradeable, UUPSUpgradeable {
    mapping(address => OracleConfig) public oracles;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _owner) external initializer {
        __Ownable_init(_owner);
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }

    function setOracle(address token, address feed, uint256 heartbeat, uint8 tokenDecimals) external onlyOwner {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(feed);

        (, int256 price,, uint256 updatedAt,) = priceFeed.latestRoundData();
        if (price <= 0) revert AzothErrors.InvalidPrice();
        if (block.timestamp - updatedAt > heartbeat) revert AzothErrors.StalePrice();

        oracles[token] = OracleConfig({ feed: feed, feedDecimals: priceFeed.decimals(), heartbeat: heartbeat, tokenDecimals: tokenDecimals });

        emit OracleSet(token, feed, heartbeat);
    }

    /// @notice Returns price in WAD (1e18). E.g., ETH at $3000 → 3000e18.
    function getPrice(address token) public view returns (uint256) {
        OracleConfig memory config = oracles[token];
        if (config.feed == address(0)) revert AzothErrors.OracleNotSet();

        (, int256 price,, uint256 updatedAt,) = AggregatorV3Interface(config.feed).latestRoundData();
        if (price <= 0) revert AzothErrors.InvalidPrice();
        if (block.timestamp - updatedAt > config.heartbeat) revert AzothErrors.StalePrice();

        return uint256(price) * (10 ** (18 - config.feedDecimals));
    }

    /// @notice Returns USD value of a token amount in WAD.
    function getValueUSD(address token, uint256 amount) public view returns (uint256) {
        uint256 price = getPrice(token);
        uint8 tokenDecimals = oracles[token].tokenDecimals;
        return (amount * price) / (10 ** tokenDecimals);
    }
}
