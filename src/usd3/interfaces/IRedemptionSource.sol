// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IRedemptionSource
/// @notice An exit through which a holder whose USD3 is not in their wallet (for example, posted as Morpho collateral)
/// sells into the redemption auction. The auction knows nothing about where the USD3 sits; each kind of position has
/// its own immutable source contract, which the auction owner allowlists.
/// @dev On a claim naming a source, the auction approves `payout` USDC to it, calls `deliver`, revokes the approval and
/// reverts unless its USD3 balance rose by exactly `shares`.
interface IRedemptionSource {
    /// @notice Free `shares` of `owner`'s USD3 and deliver them to the caller (the auction), funded by the `payout`
    /// USDC the caller approved; send `owner` whatever of the payout is left. Only the auction may call it.
    function deliver(address owner, uint256 shares, uint256 payout) external;
}
