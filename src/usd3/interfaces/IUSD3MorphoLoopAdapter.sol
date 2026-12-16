// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IMorphoBlueMarket} from "./IMorphoBlueMarket.sol";
import {IRedemptionSource} from "./IRedemptionSource.sol";

/// @title IUSD3MorphoLoopAdapter
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Redemption source for holders whose USD3 is collateral in one Morpho Blue market (USD3 collateral, USDC
/// loan). For each claim it applies the holder's signed Morpho authorization, repays their debt with the payout,
/// withdraws the sold USD3 collateral to the auction and pays any remaining USDC to the holder.
/// @dev `auth` is `abi.encode(IMorphoBlueMarket.Authorization, IMorphoBlueMarket.Signature)` authorizing this adapter,
/// or empty when the holder has already authorized it. The adapter is non-upgradeable, only ever repays first and
/// then withdraws collateral, and never sells below NAV less `maxDiscountBps`.
interface IUSD3MorphoLoopAdapter is IRedemptionSource {
    event Unwound(address indexed looper, uint256 sharesSold, uint256 usdcIn, uint256 debtRepaid, uint256 usdcToLooper);

    error ZeroAddress();
    error InvalidMarket();
    error InvalidDiscount();
    error NotAuction();
    error PriceBelowFloor();

    function morpho() external view returns (address);
    function auction() external view returns (address);
    function marketId() external view returns (bytes32);
    function marketParams() external view returns (IMorphoBlueMarket.MarketParams memory);
    /// @notice Deepest discount the adapter sells at; below `1 - lltv`, so paying the proceeds into the debt before
    /// withdrawing the collateral never leaves a healthy position unhealthy.
    function maxDiscountBps() external view returns (uint16);
}
