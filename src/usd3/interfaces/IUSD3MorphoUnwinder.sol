// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IMorphoBlueMarket} from "./IMorphoBlueMarket.sol";
import {IRedemptionSource} from "./IRedemptionSource.sol";

/// @title IUSD3MorphoUnwinder
/// @notice Redemption source for a looper's USD3 collateral on one Morpho Blue USD3/USDC market. The looper authorizes
/// this contract on Morpho Blue; on their claim the auction hands it the payout, which repays the looper's debt, and
/// the sold collateral is withdrawn to the auction. Any payout the debt does not take goes to the looper. `deliver`
/// repays by shares when the payout covers the whole debt, so no dust share is left.
/// `deliver` reverts unless the payout is at least the NAV of the shares less `maxDiscountBps`, so the price a looper
/// is paid has a floor that does not depend on the auction's logic.
interface IUSD3MorphoUnwinder is IRedemptionSource {
    event Unwound(address indexed looper, uint256 shares, uint256 payout, uint256 debtRepaid);

    error ZeroAddress();
    error InvalidMarket();
    error NotAuction();
    error InvalidDiscount();
    error PriceBelowFloor();

    function auction() external view returns (address);
    function morpho() external view returns (address);
    function marketId() external view returns (bytes32);
    /// @notice Deepest discount to NAV, in basis points, at which `deliver` sells a looper's collateral.
    function maxDiscountBps() external view returns (uint16);
    function marketParams() external view returns (IMorphoBlueMarket.MarketParams memory);
}
