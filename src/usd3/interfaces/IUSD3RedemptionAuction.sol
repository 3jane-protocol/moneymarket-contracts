// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IUSD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice The protocol's blind, discount-to-NAV redemption queue for USD3. The settler funds a reserve inside USD3:
/// it repays the origination account's MorphoCredit debt and reserves that cash for the auction in the same
/// transaction, so the cash counts in USD3's NAV and keeps earning while no other holder can withdraw it. Holders sign
/// an EIP-712 bid off-chain (shares and discount for one round). After the round's cutoff 3Jane allocates (deepest
/// discount first, pro-rata at the margin) and the settler opens the round with a Merkle root of the winning
/// allocations. During the claim period each winner claims with their signed bid: the auction withdraws NAV less
/// their discount from the reserve to them and burns all of their shares, so the discount stays in USD3 as a gain for
/// everyone who remains. Unclaimed reserve simply carries over to later rounds.
/// @dev A claim must carry the owner's signature over the bid (ECDSA, or ERC-1271 for contract wallets such as Safes),
/// so the root cannot give anyone terms they did not sign: the discount, source and round come from the signed bid, and
/// at most the signed shares are ever redeemed against it. Leaves follow OpenZeppelin's StandardMerkleTree:
/// `keccak256(bytes.concat(keccak256(abi.encode(round, owner, allocated, discountBps, source))))` with types
/// `(uint64, address, uint256, uint16, address)`. The winning allocations and tree are published. A source claim (for
/// example a Morpho looper) flash-borrows its payout from Morpho Blue to fund the source's delivery and repays it from
/// the withdrawal in the same transaction.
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
    struct Round {
        bytes32 root;
        uint64 deadline;
    }

    event AuctionInitialized(address indexed owner, address indexed settler, address indexed borrower);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SettlerSet(address indexed settler);
    event BorrowerSet(address indexed borrower);
    event SourceSet(address indexed source, bool allowed);
    event ClaimPeriodSet(uint64 claimPeriod);
    /// @param reserve The auction reserve in USD3 afterwards.
    event ReserveFunded(uint256 assets, uint256 reserve);
    event ReserveReleased(uint256 assets, uint256 reserve);
    event RoundOpened(uint64 indexed round, bytes32 root, uint64 deadline);
    /// @param usdcPaid NAV of `sharesRedeemed` less the discount, withdrawn from the reserve.
    /// @param discountShares Shares burned with nothing paid out: the discount, kept by USD3.
    event Claimed(
        uint64 indexed round,
        address indexed owner,
        address source,
        uint16 discountBps,
        uint256 sharesRedeemed,
        uint256 usdcPaid,
        uint256 discountShares
    );

    error ZeroAddress();
    error InvalidConfig();
    error NotOwner();
    error NotSettler();
    error NotMorpho();
    error PendingLoss();
    error RoundNotOver();
    error RoundAlreadyOpened();
    error InsufficientReserve();
    error ClaimPeriodOver();
    error BadSignature();
    error InvalidProof();
    error InvalidDiscount();
    error InvalidClaim();
    error AlreadyClaimed();
    error UnknownSource();
    /// @notice A redemption source delivered a different number of shares than claimed.
    error ShortDelivery(address source);

    /// @notice Repay `assets` USDC, pulled from the settler, against the borrower's MorphoCredit debt and reserve the
    /// cash in USD3 for auction claims, in one transaction.
    function fundReserve(uint256 assets) external;

    /// @notice Open `round` for claims with the Merkle root of its allocations.
    /// @dev Only after the round's cutoff (`round` is its timestamp). Claims are accepted for `claimPeriod` from now.
    function openRound(uint64 round, bytes32 root) external;

    /// @notice Sell the caller's whole allocation (`c.allocated` shares) at NAV less the discount they signed, in one
    /// call: a bid is claimed once, all or nothing. All the shares are burned; the payout is withdrawn from the
    /// reserve.
    /// @param auth For a wallet allocation, an optional USD3 permit for `c.allocated` as `abi.encode(deadline, v, r,
    /// s)`, or empty to use an existing allowance. For a source allocation, passed to the source.
    /// @return payout USDC paid for the shares, to the caller or through the source.
    function claim(Claim calldata c, bytes calldata auth) external returns (uint256 payout);

    /// @notice Morpho Blue flash-loan callback for source claims. Only Morpho Blue, and only for loans this contract
    /// took itself.
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;

    /// @notice Return `assets` of the reserve to ordinary USD3 liquidity.
    function releaseReserve(uint256 assets) external;
    function setSettler(address settler) external;
    /// @notice The MorphoCredit borrower whose debt `fundReserve` repays (the origination account).
    function setBorrower(address borrower) external;
    function setSource(address source, bool allowed) external;
    function setClaimPeriod(uint64 claimPeriod) external;
    function transferOwnership(address newOwner) external;

    /// @notice USDC paid for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);
    /// @notice The cash in USD3 reserved for claims.
    function reserve() external view returns (uint256);
    function getRound(uint64 round) external view returns (Round memory);
    /// @notice The EIP-712 digest `owner` signs for `bid`.
    function hashBid(address owner, Bid calldata bid) external view returns (bytes32);
    /// @notice Whether `owner` has claimed against `bid`.
    function claimed(address owner, Bid calldata bid) external view returns (bool);
    function usd3() external view returns (address);
    function usdc() external view returns (address);
    function morpho() external view returns (address);
    function owner() external view returns (address);
    function settler() external view returns (address);
    function borrower() external view returns (address);
    function maxDiscountBps() external view returns (uint16);
    function claimPeriod() external view returns (uint64);
    function isSource(address source) external view returns (bool);
}
