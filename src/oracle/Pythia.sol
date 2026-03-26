// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import { OwnableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IPythia } from "../interfaces/IPythia.sol";
import { AzothErrors } from "../libraries/AzothErrors.sol";
import { PythiaLib } from "./PythiaLib.sol";

/// @dev Minimal interface for a Chainlink-compatible aggregator.
interface AggregatorV3Interface {
    /// @notice Returns the number of decimals in the price answer.
    function decimals() external view returns (uint8);

    /// @notice Returns the latest price round data.
    /// @return roundId       The round ID.
    /// @return answer        The price answer (must be > 0).
    /// @return startedAt     Timestamp the round started.
    /// @return updatedAt     Timestamp the round was last updated.
    /// @return answeredInRound The round ID in which the answer was computed.
    function latestRoundData() external view returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title Pythia
/// @notice Chainlink-compatible price oracle that normalizes all prices to 18-decimal WAD.
///         Each token is registered with its feed address, heartbeat, and native decimals.
///         Price validity (positive + fresh) is enforced on every read.
/// @dev    UUPS upgradeable. Only the owner may register or update oracle configs.
contract Pythia is IPythia, OwnableUpgradeable, UUPSUpgradeable {
    using PythiaLib for int256;

    /// @notice Registered oracle configurations keyed by token address.
    mapping(address => OracleConfig) public oracles;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialize the oracle contract.
    /// @param _owner Address that will own the contract and may register feeds.
    function initialize(address _owner) external initializer {
        __Ownable_init(_owner);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal override onlyOwner { }

    // ═══════════════════════════════════════════════════════════
    //                         ADMIN
    // ═══════════════════════════════════════════════════════════

    /// @notice Register or update a Chainlink price feed for a token.
    ///         Validates that the feed is live and returning a positive price before storing.
    /// @param token          Token address to associate with this feed.
    /// @param feed           Chainlink aggregator address.
    /// @param heartbeat      Maximum allowed staleness in seconds (e.g. 86400 for daily feeds).
    /// @param tokenDecimals  Native decimals of `token` (e.g. 18 for WETH, 6 for USDC).
    function setOracle(address token, address feed, uint256 heartbeat, uint8 tokenDecimals) external onlyOwner {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(feed);
        (, int256 price,, uint256 updatedAt,) = priceFeed.latestRoundData();

        // Validate the feed is alive before committing to storage
        PythiaLib.validateAnswer(price, updatedAt, heartbeat);

        uint8 feedDecimals = priceFeed.decimals();
        if (feedDecimals > 18) revert AzothErrors.ExceedsBounds();

        oracles[token] = OracleConfig({ feed: feed, feedDecimals: feedDecimals, heartbeat: heartbeat, tokenDecimals: tokenDecimals });

        emit OracleSet(token, feed, heartbeat);
    }

    // ═══════════════════════════════════════════════════════════
    //                          VIEWS
    // ═══════════════════════════════════════════════════════════

    /// @notice Returns the current price of `token` in WAD (1e18 precision).
    ///         Reverts if the oracle is not configured, the price is non-positive,
    ///         or the round is stale beyond the registered heartbeat.
    /// @param token  Token address to price.
    /// @return       Price in WAD (e.g. ETH at $3000 → 3000e18).
    function getPrice(address token) public view returns (uint256) {
        OracleConfig memory config = oracles[token];
        if (config.feed == address(0)) revert AzothErrors.OracleNotSet();

        (, int256 price,, uint256 updatedAt,) = AggregatorV3Interface(config.feed).latestRoundData();

        PythiaLib.validateAnswer(price, updatedAt, config.heartbeat);

        return PythiaLib.normalizePrice(price, config.feedDecimals);
    }

    /// @notice Returns the USD value of `amount` of `token` in WAD.
    ///         Equivalent to `amount * getPrice(token) / 10^tokenDecimals`.
    /// @param token   Token address.
    /// @param amount  Token amount in native decimals.
    /// @return        USD value in WAD (e.g. 1 WETH at $3000 → 3000e18).
    function getValueUSD(address token, uint256 amount) public view returns (uint256) {
        uint256 price = getPrice(token);
        return PythiaLib.tokenValueUSD(amount, price, oracles[token].tokenDecimals);
    }
}
