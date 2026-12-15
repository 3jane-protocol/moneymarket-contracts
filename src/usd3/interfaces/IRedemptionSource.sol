// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IRedemptionSource
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice A way for a holder whose USD3 is not in their wallet (for example, posted as collateral elsewhere) to sell
/// into the redemption auction. The auction knows nothing about where the USD3 sits: it asks the source how much it
/// can deliver, hands it the seller's payout and expects the shares back in the same call.
/// @dev Fill protocol, per bid: the auction approves `usdcIn` USDC to the source, calls `deliver`, then checks its own
/// USD3 balance rose by exactly `shares` and revokes the approval. The source may pull up to `usdcIn` and must pass any
/// USDC it does not need to the owner; whatever it does with the payout is between the source and the owner.
/// Sources are allowlisted by the auction owner.
interface IRedemptionSource {
    /// @notice Bring any external state `deliverable` reads up to date. The auction calls it once per settlement,
    /// before reading the book.
    function prepare() external;

    /// @notice Deliver `shares` USD3 belonging to `owner` to the caller, funded by up to `usdcIn` USDC the caller has
    /// approved. Called only by the auction.
    function deliver(address owner, uint256 shares, uint256 usdcIn) external;

    /// @notice USD3 shares (up to `shares`) the source can deliver for `owner` at `discountBps` right now; zero when
    /// it cannot deliver at all.
    function deliverable(address owner, uint256 shares, uint16 discountBps) external view returns (uint256);

    /// @notice Deepest discount the source accepts. The auction rejects deeper bids against this source.
    function maxDiscountBps() external view returns (uint16);
}
