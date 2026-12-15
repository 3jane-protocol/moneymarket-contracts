// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IMorphoBlueMarket} from "./IMorphoBlueMarket.sol";
import {IRedemptionSource} from "./IRedemptionSource.sol";

/// @title IUSD3MorphoLoopAdapter
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Redemption source for holders whose USD3 is collateral in one Morpho Blue market (USD3 collateral, USDC
/// loan). For each fill it repays the holder's debt with the payout, withdraws the sold USD3 collateral to the auction
/// and pays any remaining USDC to the holder.
/// @dev Holders authorize this adapter on Morpho Blue (`setAuthorization`), not the auction: the adapter is
/// non-upgradeable and only ever repays first, then withdraws collateral, at no less than NAV less `maxDiscountBps`.
interface IUSD3MorphoLoopAdapter is IRedemptionSource {
    event Unwound(address indexed looper, uint256 sharesSold, uint256 usdcIn, uint256 debtRepaid, uint256 usdcToLooper);
    event PayoutDeferred(address indexed looper, uint256 usdc);
    event OwedWithdrawn(address indexed looper, address indexed to, uint256 usdc);

    error ZeroAddress();
    error InvalidMarket();
    error InvalidDiscount();
    error NotAuction();
    error PriceBelowFloor();

    /// @notice Withdraw USDC a fill could not deliver to the caller, to `to`.
    function withdrawOwed(address to) external;

    function morpho() external view returns (address);
    function auction() external view returns (address);
    function marketId() external view returns (bytes32);
    function marketParams() external view returns (IMorphoBlueMarket.MarketParams memory);
    function owedUsdc(address looper) external view returns (uint256);
}
