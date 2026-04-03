// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

library TokenMath {
    uint256 constant WAD = 1e18;
    uint256 constant CHAINLINK_BASE = 1e8;

    /// @notice Convert token amount from native decimals to WAD (18 decimals)
    function normalize(uint256 amount, uint8 dec) internal pure returns (uint256) {
        if (dec < 18) {
            unchecked {
                return amount * 10 ** (18 - dec);
            }
        } else if (dec > 18) {
            unchecked {
                return amount / 10 ** (dec - 18);
            }
        }
        return amount;
    }

    /// @notice Convert WAD amount back to native decimals
    function denormalize(uint256 wad, uint8 dec) internal pure returns (uint256) {
        if (dec < 18) {
            unchecked {
                return wad / 10 ** (18 - dec);
            }
        } else if (dec > 18) {
            unchecked {
                return wad * 10 ** (dec - 18);
            }
        }
        return wad;
    }

    /// @notice Convert token amount to USD value in WAD
    /// @param amount Token amount in native decimals
    /// @param priceUSD Price in WAD (18 decimals), as returned by PriceFetcher.readUSD
    /// @param dec Token decimals
    function toUSD(uint256 amount, uint256 priceUSD, uint8 dec) internal pure returns (uint256) {
        return normalize(amount, dec) * priceUSD / WAD;
    }

    /// @notice Convert USD value (WAD) to token amount in native decimals
    /// @param valueWAD USD value in WAD
    /// @param priceUSD Price in WAD (18 decimals), as returned by PriceFetcher.readUSD
    /// @param dec Token decimals
    function fromUSD(uint256 valueWAD, uint256 priceUSD, uint8 dec) internal pure returns (uint256) {
        return denormalize(valueWAD * WAD / priceUSD, dec);
    }
}
