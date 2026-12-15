// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IMorphoBlueMarket} from "./IMorphoBlueMarket.sol";

/// @title IUSD3MorphoLoopAdapter
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Lets holders whose USD3 is collateral in one Morpho Blue market (USD3 collateral, USDC loan) sell into the
/// redemption auction. For each fill it repays the holder's debt with the sale proceeds, withdraws the sold USD3
/// collateral to the auction, which redeems it, and pays any remaining USDC to the holder.
/// @dev Holders authorize this adapter on Morpho Blue (`setAuthorization`), not the auction: the adapter is
/// non-upgradeable and only ever repays first, then withdraws collateral, at no less than NAV less `maxDiscountBps`.
interface IUSD3MorphoLoopAdapter {
    event Unwound(address indexed looper, uint256 sharesSold, uint256 usdcIn, uint256 debtRepaid, uint256 usdcToLooper);
    event PayoutDeferred(address indexed looper, uint256 usdc);
    event OwedWithdrawn(address indexed looper, address indexed to, uint256 usdc);

    error ZeroAddress();
    error InvalidMarket();
    error InvalidDiscount();
    error NotAuction();
    error PriceBelowFloor();

    /// @notice Accrue the market's interest so `deliverable` reads current debt.
    function accrueInterest() external;

    /// @notice Sell `shares` of `looper`'s collateral for `usdcIn` USDC pulled from the auction. Only the auction.
    /// @return debtRepaid USDC applied to the looper's debt; the rest goes to the looper.
    function unwind(address looper, uint256 shares, uint256 usdcIn, address usd3Receiver)
        external
        returns (uint256 debtRepaid);

    /// @notice Withdraw USDC an unwind could not deliver to the caller, to `to`.
    function withdrawOwed(address to) external;

    /// @notice Largest share of `looper`'s collateral (up to `shares`) the auction can sell at `discountBps`: zero
    /// unless the adapter is authorized, the discount is within `maxDiscountBps` and the position is healthy both
    /// before and after the sale. Reads debt as of the market's last accrual.
    function deliverable(address looper, uint256 shares, uint16 discountBps) external view returns (uint256);

    function morpho() external view returns (address);
    function auction() external view returns (address);
    function marketId() external view returns (bytes32);
    function marketParams() external view returns (IMorphoBlueMarket.MarketParams memory);
    /// @notice Deepest discount a Morpho-collateral bid may carry; below `1 - lltv` so a sale never worsens health.
    function maxDiscountBps() external view returns (uint16);
    function owedUsdc(address looper) external view returns (uint256);
}
