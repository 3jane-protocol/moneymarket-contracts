// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IUSD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice The protocol's blind, discount-to-NAV redemption queue for USD3. Holders sign an EIP-712 bid off-chain
/// (shares and discount for one round); it approves nothing and is not sent on-chain until they claim. After the
/// round's cutoff 3Jane allocates (deepest discount first, pro-rata at the margin), its managers send the round's
/// repayment USDC to this contract, and the settler opens the round with a Merkle root of the winning allocations.
/// During the claim period each winner claims with their signed bid and its allocation: their shares are taken, the
/// repayment for them is applied to the origination account's MorphoCredit debt, the shares are redeemed from USD3 in
/// the same transaction and burned, the winner is paid NAV at claim time less the discount they signed, and the
/// difference goes back to USD3. After the period, unused funding goes to the refund recipient the owner sets.
/// @dev A claim must carry the owner's signature over the bid (ECDSA, or ERC-1271 for contract wallets such as Safes),
/// so the root cannot give anyone terms they did not sign: the discount, source and round come from the signed bid, and
/// at most the signed shares are ever redeemed against it. Leaves follow OpenZeppelin's StandardMerkleTree:
/// `keccak256(bytes.concat(keccak256(abi.encode(round, owner, allocated, discountBps, source))))` with types
/// `(uint64, address, uint256, uint16, address)`. The book and tree are published so a holder left out can prove their
/// bid with its signature.
interface IUSD3RedemptionAuction {
    /// @notice A holder's offer, signed off-chain as EIP-712 `Bid(address owner,uint256 shares,uint16 discountBps,
    /// uint64 round,address source)` with `owner` the holder.
    /// @param shares Most USD3 shares the holder will sell.
    /// @param discountBps Discount to NAV the holder accepts, in basis points.
    /// @param round The round (its cutoff timestamp) the bid is for.
    /// @param source Zero for USD3 in the holder's wallet, otherwise the allowlisted source that delivers it.
    struct Bid {
        uint256 shares;
        uint16 discountBps;
        uint64 round;
        address source;
    }

    /// @notice What a winner submits to claim.
    /// @param bid The caller's bid.
    /// @param signature The caller's signature over `bid`.
    /// @param allocated Shares 3Jane allocated to the bid, at most `bid.shares`; part of the leaf.
    /// @param proof Merkle proof of the leaf in the round's root.
    struct Claim {
        Bid bid;
        bytes signature;
        uint256 allocated;
        bytes32[] proof;
    }

    /// @param root Merkle root of the round's allocations; zero until the round is opened.
    /// @param deadline Last timestamp at which the round's allocations can be claimed.
    /// @param funding Repayment USDC still reserved for the round.
    struct Round {
        bytes32 root;
        uint64 deadline;
        uint256 funding;
    }

    event AuctionInitialized(address indexed owner, address indexed settler, address indexed borrower);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SettlerSet(address indexed settler);
    event BorrowerSet(address indexed borrower);
    event RefundRecipientSet(address indexed refundRecipient);
    event SourceSet(address indexed source, bool allowed);
    event ClaimPeriodSet(uint64 claimPeriod);
    event RoundOpened(uint64 indexed round, bytes32 root, uint256 funding, uint64 deadline);
    /// @param repaid Repayment applied to the borrower's debt, equal to the NAV of the shares redeemed.
    /// @param returnedToUsd3 The discount, sent back to USD3.
    event Claimed(
        uint64 indexed round,
        address indexed owner,
        address source,
        uint16 discountBps,
        uint256 sharesRedeemed,
        uint256 usdcPaid,
        uint256 repaid,
        uint256 returnedToUsd3
    );
    event RoundClosed(uint64 indexed round, uint256 returned);

    error ZeroAddress();
    error InvalidConfig();
    error NotOwner();
    error NotSettler();
    error PendingLoss();
    error RoundNotOver();
    error RoundAlreadyOpened();
    error InsufficientFunding();
    error ClaimPeriodOver();
    error ClaimPeriodActive();
    error BadSignature();
    error InvalidProof();
    error InvalidDiscount();
    error InvalidClaim();
    error UnknownSource();
    /// @notice A redemption source delivered a different number of shares than claimed.
    error ShortDelivery(address source);

    /// @notice Open `round` for claims, reserving `funding` USDC already sent to this contract for its repayments.
    /// @dev Only after the round's cutoff (`round` is its timestamp). Claims are accepted for `claimPeriod` from now.
    /// A source claim also draws its payout from the round's funding until the redemption returns it, so fund the
    /// round at least that far above the NAV allocated.
    function openRound(uint64 round, bytes32 root, uint256 funding) external;

    /// @notice Redeem up to the caller's allocation at NAV less the discount they signed.
    /// @param shares Shares to redeem now; an allocation may be claimed in several calls, up to its size in total.
    /// @param auth For a wallet allocation, an optional USD3 permit for `shares` as `abi.encode(deadline, v, r, s)`,
    /// or empty to use an existing allowance. For a source allocation, passed to the source.
    /// @return payout USDC paid for the shares, to the caller or through the source.
    function claim(Claim calldata c, uint256 shares, bytes calldata auth) external returns (uint256 payout);

    /// @notice After the claim period, send the round's unused funding to the refund recipient.
    function closeRound(uint64 round) external;

    function setSettler(address settler) external;
    /// @notice The MorphoCredit borrower whose debt each claim's repayment is applied to (the origination account).
    function setBorrower(address borrower) external;
    /// @notice Where `closeRound` sends unused funding.
    function setRefundRecipient(address refundRecipient) external;
    function setSource(address source, bool allowed) external;
    function setClaimPeriod(uint64 claimPeriod) external;
    function transferOwnership(address newOwner) external;

    /// @notice USDC paid for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);
    function getRound(uint64 round) external view returns (Round memory);
    /// @notice The EIP-712 digest `owner` signs for `bid`.
    function hashBid(address owner, Bid calldata bid) external view returns (bytes32);
    /// @notice Shares redeemed so far against `owner`'s `bid`.
    function claimed(address owner, Bid calldata bid) external view returns (uint256);
    /// @notice USDC reserved across all rounds not yet closed.
    function reserved() external view returns (uint256);
    function usd3() external view returns (address);
    function usdc() external view returns (address);
    function owner() external view returns (address);
    function settler() external view returns (address);
    function borrower() external view returns (address);
    function refundRecipient() external view returns (address);
    function maxDiscountBps() external view returns (uint16);
    function claimPeriod() external view returns (uint64);
    function isSource(address source) external view returns (bool);
}
