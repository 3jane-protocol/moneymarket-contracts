// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IUSD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice The protocol's discount-to-NAV redemption queue for USD3. Holders post a bid on-chain (how many USD3 shares
/// they will redeem and the discount to NAV they accept) and keep the USD3 in their wallet, or wherever an allowlisted
/// redemption source can deliver it from (see `IRedemptionSource`). Once a week the settler sends the week's loan
/// repayments and settles the whole book in one transaction: the repayment is applied to the origination account's
/// MorphoCredit debt, the bought shares are redeemed from USD3
/// against that cash and burned, each seller is paid NAV less their own discount, and the difference goes back to
/// USD3 for the holders who stay.
interface IUSD3RedemptionAuction {
    /// @notice A holder's standing offer. One per holder; placing again replaces it.
    /// @param shares USD3 shares still offered.
    /// @param discountBps Discount to NAV the holder accepts, in basis points.
    /// @param source Where the shares come from: zero for the holder's wallet, otherwise an allowlisted
    /// `IRedemptionSource` that delivers them for the holder.
    struct Bid {
        uint128 shares;
        uint16 discountBps;
        address source;
    }

    event AuctionInitialized(address indexed owner, address indexed settler, address indexed borrower);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SettlerSet(address indexed settler);
    event BorrowerSet(address indexed borrower);
    event SourceSet(address indexed source, bool allowed);
    event BidPlaced(address indexed owner, uint256 shares, uint16 discountBps, address indexed source);
    event BidCancelled(address indexed owner);
    /// @notice A bid had nothing deliverable at settlement and was removed.
    event BidRemoved(uint64 indexed round, address indexed owner);
    event BidFilled(
        uint64 indexed round, address indexed owner, uint16 discountBps, uint256 sharesRedeemed, uint256 usdcPaid
    );
    /// @param repaid Repayment applied to the borrower's debt, equal to the NAV of the shares redeemed.
    /// @param paidToSellers USDC paid to sellers.
    /// @param sharesBurned USD3 shares redeemed and burned.
    /// @param returnedToUsd3 The discount, sent back to USD3.
    event RoundSettled(
        uint64 indexed round,
        uint256 usdcCap,
        uint256 repaid,
        uint256 paidToSellers,
        uint256 sharesBurned,
        uint256 returnedToUsd3
    );
    event PayoutDeferred(address indexed owner, uint256 usdc);
    event OwedWithdrawn(address indexed owner, address indexed to, uint256 usdc);

    error ZeroAddress();
    error InvalidConfig();
    error NotOwner();
    error NotSettler();
    error BidTooSmall();
    error InvalidDiscount();
    error NoBid();
    error UnknownSource();
    /// @notice A redemption source delivered a different number of shares than its fill.
    error ShortDelivery(address source);
    error Reentrancy();
    error PendingLoss();
    /// @notice `settle` must list every active bidder exactly once.
    error IncompleteBook();
    error NotBidder(uint256 index);
    error DuplicateBidder(uint256 index);
    error NotSorted(uint256 index);

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @notice Post or replace the caller's bid.
    /// @param source Zero to sell USD3 from the caller's wallet, which must approve this contract for `shares`.
    /// Otherwise an allowlisted redemption source, set up as that source requires (for the Morpho adapter: a Morpho
    /// Blue authorization); the discount is capped at the source's `maxDiscountBps`.
    function placeBid(uint256 shares, uint16 discountBps, address source) external;

    /// @notice Withdraw the caller's bid.
    function cancelBid() external;

    /// @notice Withdraw USDC a settlement payout could not deliver, to `to`.
    function withdrawOwed(address to) external;

    /*//////////////////////////////////////////////////////////////
                                SETTLER
    //////////////////////////////////////////////////////////////*/

    /// @notice Settle the whole book with this week's repayment cash, pulled from the settler.
    /// @dev The settler needs `repaid` USDC (the NAV of the shares redeemed, at most `usdcCap` plus one unit of
    /// rounding per fill) plus the payouts for source-delivered fills, which are returned to it in the same
    /// transaction.
    /// @param sortedBidders Every active bidder exactly once, sorted by discount descending, then address ascending.
    /// @param usdcCap Most repayment cash to apply this round; levels fill deepest first until the NAV redeemed reaches
    /// it.
    /// @return sharesBurned USD3 shares redeemed and burned.
    /// @return paidToSellers USDC paid to sellers.
    function settle(address[] calldata sortedBidders, uint256 usdcCap)
        external
        returns (uint256 sharesBurned, uint256 paidToSellers);

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    function setSettler(address settler) external;
    /// @notice The MorphoCredit borrower whose debt each round's repayment is applied to (the origination account).
    function setBorrower(address borrower) external;
    /// @notice Allow or disallow a redemption source. Bids against a disallowed source are removed at the next
    /// settlement.
    function setSource(address source, bool allowed) external;
    function transferOwnership(address newOwner) external;

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function usd3() external view returns (address);
    function usdc() external view returns (address);
    function owner() external view returns (address);
    function settler() external view returns (address);
    function borrower() external view returns (address);
    function isSource(address source) external view returns (bool);
    function sources() external view returns (address[] memory);
    function tickBps() external view returns (uint16);
    function maxDiscountBps() external view returns (uint16);
    function minBidShares() external view returns (uint128);
    /// @notice Number of rounds settled so far.
    function round() external view returns (uint64);
    function bidOf(address owner) external view returns (Bid memory);
    /// @notice Active bidders, in no particular order. The settler sorts them off-chain.
    function bidders() external view returns (address[] memory);
    function bidderCount() external view returns (uint256);
    function owedUsdc(address owner) external view returns (uint256);
    /// @notice USDC paid to a seller for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);
}
