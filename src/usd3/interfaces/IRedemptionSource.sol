// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IRedemptionSource
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice A way for a holder whose USD3 is not in their wallet (for example, posted as collateral elsewhere) to sell
/// into the redemption auction. The auction knows nothing about where the USD3 sits.
/// @dev Per claim, the auction approves `usdcIn` USDC to the source, calls `deliver`, revokes the approval and reverts
/// unless its USD3 balance rose by exactly `shares`. Sources are allowlisted by the auction owner.
interface IRedemptionSource {
    /// @notice Apply `owner`'s signed authorization `auth` (source-specific encoding), then deliver `shares` USD3 of
    /// theirs to the caller, funded by up to `usdcIn` USDC the caller has approved. Any USDC not needed goes to
    /// `owner`. Called only by the auction.
    function deliver(address owner, uint256 shares, uint256 usdcIn, bytes calldata auth) external;
}
