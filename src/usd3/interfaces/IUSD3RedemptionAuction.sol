// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IUSD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice The protocol's blind, discount-to-NAV redemption queue for USD3. Holders sign a bid off-chain (shares and
/// discount for one round) together with the authorization that lets the auction take the shares: a USD3 permit for
/// wallet USD3, or what an allowlisted redemption source needs (for example a Morpho Blue authorization). Nothing is
/// on-chain until the settler sweeps the round: it submits the fills it allocated off-chain, the week's repayment is
/// applied to the origination account's MorphoCredit debt, the shares are redeemed from USD3 in the same transaction
/// and burned, each seller is paid NAV less their own discount, and the difference goes back to USD3.
/// @dev Bids are not binding and last one round: a holder who moves their USD3, revokes the allowance or spends the
/// signed permit's or authorization's nonce drops out, and the settler leaves them out of the sweep. Allocation
/// (deepest discount first, pro-rata at the margin) is computed off-chain; the round's book is committed by `bookRoot`
/// and published so it can be checked.
interface IUSD3RedemptionAuction {
    /// @notice A holder's signed offer for one round.
    /// @param owner The holder, who signs the bid.
    /// @param shares Most USD3 shares the holder will sell.
    /// @param discountBps Discount to NAV the holder accepts, in basis points.
    /// @param round The round (its cutoff timestamp) the bid is for.
    /// @param nonce Holder-chosen; identifies the bid so its fills can be totalled.
    /// @param source Zero for USD3 in the holder's wallet, otherwise the allowlisted source that delivers it.
    struct Bid {
        address owner;
        uint256 shares;
        uint16 discountBps;
        uint64 round;
        uint256 nonce;
        address source;
    }

    /// @param bid The signed terms.
    /// @param signature The owner's EIP-712 signature over `bid`.
    /// @param auth For a wallet bid, the owner's USD3 permit for `bid.shares` as `abi.encode(deadline, v, r, s)`, or
    /// empty to rely on an existing allowance. For a source bid, passed to the source.
    /// @param shares Shares to redeem from this bid in this sweep. A bid may be filled across several sweeps of its
    /// round, up to `bid.shares` in total.
    struct Fill {
        Bid bid;
        bytes signature;
        bytes auth;
        uint256 shares;
    }

    event AuctionInitialized(address indexed owner, address indexed settler, address indexed borrower);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SettlerSet(address indexed settler);
    event BorrowerSet(address indexed borrower);
    event SourceSet(address indexed source, bool allowed);
    event BidFilled(
        uint64 indexed round,
        address indexed owner,
        uint256 nonce,
        uint16 discountBps,
        uint256 sharesRedeemed,
        uint256 usdcPaid
    );
    /// @param bookRoot Merkle root of every bid 3Jane received for the round.
    /// @param repaid Repayment applied to the borrower's debt, equal to the NAV of the shares redeemed.
    /// @param returnedToUsd3 The discount, sent back to USD3.
    event Swept(
        uint64 indexed round,
        bytes32 bookRoot,
        uint256 repaid,
        uint256 paidToSellers,
        uint256 sharesBurned,
        uint256 returnedToUsd3
    );

    error ZeroAddress();
    error InvalidConfig();
    error NotOwner();
    error NotSettler();
    error PendingLoss();
    error RoundNotClosed();
    error WrongRound(uint256 index);
    error BadSignature(uint256 index);
    error InvalidDiscount(uint256 index);
    error InvalidFill(uint256 index);
    error UnknownSource(uint256 index);
    /// @notice A redemption source delivered a different number of shares than its fill.
    error ShortDelivery(address source);

    /// @notice Redeem `fills` for `round`, funded by this week's repayment cash pulled from the settler.
    /// @dev Pulls the NAV of the shares redeemed (the repayment) plus the payouts for source fills, which come back to
    /// the settler in the same transaction. Any fill that cannot execute reverts the sweep. A round can be swept in as
    /// many calls as needed, across blocks; each call settles on its own, and a bid's fills are totalled across them.
    /// @return sharesBurned USD3 shares redeemed and burned.
    /// @return paidToSellers USDC paid to sellers.
    function sweep(uint64 round, bytes32 bookRoot, Fill[] calldata fills)
        external
        returns (uint256 sharesBurned, uint256 paidToSellers);

    function setSettler(address settler) external;
    /// @notice The MorphoCredit borrower whose debt each sweep's repayment is applied to (the origination account).
    function setBorrower(address borrower) external;
    function setSource(address source, bool allowed) external;
    function transferOwnership(address newOwner) external;

    /// @notice The EIP-712 digest an owner signs for `bid`.
    function hashBid(Bid calldata bid) external view returns (bytes32);
    /// @notice USDC paid to a seller for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);
    function usd3() external view returns (address);
    function usdc() external view returns (address);
    function owner() external view returns (address);
    function settler() external view returns (address);
    function borrower() external view returns (address);
    function maxDiscountBps() external view returns (uint16);
    /// @notice Shares filled so far against the bid `(owner, nonce)`.
    function filledShares(address owner, uint256 nonce) external view returns (uint256);
    function isSource(address source) external view returns (bool);
}
