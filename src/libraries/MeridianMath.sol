// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @title MeridianMath
/// @notice Fixed-point math for the waterfall's per-share accounting (WAD = 1e18).
library MeridianMath {
    uint256 internal constant WAD = 1e18;

    /// @notice Multiply two WAD-denominated values
    function wadMul(uint256 a, uint256 b) internal pure returns (uint256) {
        return (a * b) / WAD;
    }

    /// @notice Divide two WAD-denominated values. Requires b > 0.
    function wadDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        require(b > 0, "MeridianMath: div by zero");
        return (a * WAD) / b;
    }

    /// @notice Return the minimum of two values
    function min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }
}
