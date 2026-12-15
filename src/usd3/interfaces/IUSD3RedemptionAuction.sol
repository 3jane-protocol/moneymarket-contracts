// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IUSD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Discount-to-NAV redemption book for USD3. Holders post a bid on-chain (how many USD3 shares they will sell
/// and the discount to NAV they accept), approve the auction for those shares and keep the USD3 in their wallet. The
/// settler settles the whole book in one transaction against a USDC cap: deepest discount first, the level the cap
/// runs out in pro-rata, each seller paid NAV at settlement less their own discount.
interface IUSD3RedemptionAuction {
    /// @notice A holder's standing offer. One per holder; placing again replaces it.
    /// @param shares USD3 shares still offered.
    /// @param discountBps Discount to NAV the holder accepts, in basis points.
    /// @param fromMorpho Shares come from the holder's collateral in the Morpho adapter's market, not their wallet.
    struct Bid {
        uint128 shares;
        uint16 discountBps;
        bool fromMorpho;
    }

    event AuctionInitialized(address indexed owner, address indexed settler, address indexed sink);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SettlerSet(address indexed settler);
    event SinkSet(address indexed sink);
    event MorphoAdapterSet(address indexed adapter);
    event BidPlaced(address indexed owner, uint256 shares, uint16 discountBps, bool fromMorpho);
    event BidCancelled(address indexed owner);
    /// @notice A bid had nothing deliverable (no balance or allowance) at settlement and was removed.
    event BidRemoved(uint64 indexed round, address indexed owner);
    event BidFilled(
        uint64 indexed round, address indexed owner, uint16 discountBps, uint256 sharesSold, uint256 usdcPaid
    );
    event RoundSettled(uint64 indexed round, uint256 usdcCap, uint256 usdcSpent, uint256 sharesBought);
    event PayoutDeferred(address indexed owner, uint256 usdc);
    event OwedWithdrawn(address indexed owner, address indexed to, uint256 usdc);

    error ZeroAddress();
    error InvalidConfig();
    error NotOwner();
    error NotSettler();
    error BidTooSmall();
    error InvalidDiscount();
    error NoBid();
    error MorphoBidsDisabled();
    error InvalidAdapter();
    error PendingLoss();
    /// @notice `settle` must list every active bidder exactly once.
    error IncompleteBook();
    error NotBidder(uint256 index);
    error DuplicateBidder(uint256 index);
    error NotSorted(uint256 index);

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @notice Post or replace the caller's bid. The caller must also approve this contract for `shares` USD3.
    function placeBid(uint256 shares, uint16 discountBps) external;

    /// @notice Post or replace the caller's bid to sell USD3 that is collateral in the Morpho adapter's market. The
    /// caller must authorize the adapter on Morpho Blue. Each fill repays the caller's debt from the proceeds before
    /// the collateral is withdrawn; the discount is capped at the adapter's `maxDiscountBps`.
    function placeMorphoBid(uint256 shares, uint16 discountBps) external;

    /// @notice Withdraw the caller's bid.
    function cancelBid() external;

    /// @notice Withdraw USDC a settlement payout could not deliver, to `to`.
    function withdrawOwed(address to) external;

    /*//////////////////////////////////////////////////////////////
                                SETTLER
    //////////////////////////////////////////////////////////////*/

    /// @notice Settle the whole book, spending at most `usdcCap` USDC pulled from the settler.
    /// @param sortedBidders Every active bidder exactly once, sorted by discount, deepest first.
    /// @return spent USDC paid to sellers.
    /// @return bought USD3 shares delivered to the sink.
    function settle(address[] calldata sortedBidders, uint256 usdcCap) external returns (uint256 spent, uint256 bought);

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    function setSettler(address settler) external;
    function setSink(address sink) external;
    /// @notice Set the Morpho adapter, or zero to stop Morpho bids filling. The adapter must name this auction.
    function setMorphoAdapter(address adapter) external;
    function transferOwnership(address newOwner) external;

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function usd3() external view returns (address);
    function usdc() external view returns (address);
    function owner() external view returns (address);
    function settler() external view returns (address);
    function sink() external view returns (address);
    function morphoAdapter() external view returns (address);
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
    /// @notice USDC paid for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);
}
