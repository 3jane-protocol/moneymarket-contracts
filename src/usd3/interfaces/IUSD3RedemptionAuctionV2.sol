// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUSD3} from "./IUSD3.sol";
import {IMorphoBlueFlashLoanCallback} from "./IMorphoBlueFlashLoan.sol";

/// @title IUSD3RedemptionAuctionV2
/// @notice Redeems USD3 below NAV out of USD3's own cash; the auction holds no funding. For each round the root poster
/// posts a Merkle root of allocations `(round, owner, allocation, discountBps)`; holders trust that root and there are
/// no signed bids. An allocation's owner claims it before the round's deadline, in one claim or several, and is paid
/// NAV less their discount. Each claim names its source: zero for USD3 in the owner's wallet, otherwise the
/// allowlisted `IRedemptionSource` that frees it (for example `USD3MorphoUnwinder` for a Morpho Blue loop), so a
/// winner can sell from their wallet, their loop, or both.
///
/// A claim redeems the claimer's shares from USD3 for their NAV and pays the claimer NAV less the discount. The spread
/// (NAV less payout) stays here as USDC until anyone sweeps it to the owner-set spread recipient. A source claim
/// flash-borrows the payout from Morpho Blue to hand to the source, which frees the shares, and repays the flash loan
/// from the redemption, so no claim needs USDC held here.
///
/// Claims draw USD3's cash, including cash its ring fence reserves for origination when this contract is on USD3's
/// ring-fence bypass list, without repaying any debt. The owner-set `roundCap` bounds the NAV one round can redeem.
/// @dev The auction is upgradeable (a TransparentUpgradeableProxy): its owner sets roles, sources and the cap, and the
/// proxy's admin can replace its logic.
interface IUSD3RedemptionAuctionV2 is IMorphoBlueFlashLoanCallback {
    event RoundOpened(uint64 indexed round, bytes32 root, uint64 deadline);
    event RoundClosed(uint64 indexed round);
    event SourceSet(address indexed source, bool allowed);
    event RootPosterSet(address indexed rootPoster);
    event SpreadRecipientSet(address indexed recipient);
    event RoundCapSet(uint256 cap);
    event SpreadSwept(address indexed recipient, uint256 amount);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    /// @param spread USDC the claim left here: the redeemed NAV less `payout`.
    event Claimed(
        uint64 indexed round,
        address indexed owner,
        uint256 shares,
        uint16 discountBps,
        address source,
        uint256 payout,
        uint256 spread
    );

    error ZeroAddress();
    error NotOwner();
    error NotRootPoster();
    error NotAuthorized();
    error UnknownSource();
    error ShortDelivery();
    error InvalidRound();
    error RoundAlreadyOpened();
    error ClaimPeriodOver();
    error ExceedsAllocation();
    error ClaimTooSmall();
    error InvalidProof();
    error InvalidDiscount();
    error PendingLoss();
    error RoundCapExceeded();
    error UnexpectedCallback();

    /// @notice Sets the owner, the root poster, the spread recipient and the per-round cap. Callable once, on the
    /// proxy.
    function initialize(address owner_, address rootPoster_, address spreadRecipient_, uint256 roundCap_) external;

    /// @notice Opens `round` with its allocation `root`, claimable until `deadline` inclusive (`deadline` must be
    /// nonzero and not in the past). Root poster only; a round opens once. A root cannot take principal: every claim
    /// burns the claimer's USD3 and pays at most its NAV. It can direct up to `roundCap` of USD3's cash to its
    /// allocations.
    function openRound(uint64 round, bytes32 root, uint64 deadline) external;

    /// @notice Closes an open `round` immediately by zeroing its deadline, preventing further claims while preserving
    /// its root (so the id cannot be reopened) and `drawn` total. Callable by the root poster or the owner without a
    /// delay.
    function closeRound(uint64 round) external;

    /// @notice Sells `shares` of the caller's `allocation` in `round`. Callable repeatedly until the allocation is used
    /// up; each claim takes at least `MIN_CLAIM_SHARES` unless it takes the rest. From the wallet
    /// (`source == address(0)`) the caller must have approved this contract for `shares` of USD3 and is paid here.
    /// From a source, the source must be allowlisted and set up by the caller (a Morpho looper authorizes the unwinder
    /// on Morpho Blue); the payout goes to the source, which frees the shares, delivers them here and pays the caller
    /// the rest. Reverts `InvalidDiscount` above `MAX_DISCOUNT_BPS`.
    /// @dev Reverts if the NAV the round has redeemed would exceed `roundCap`, while USD3 has a loss `report()` has not
    /// recognised (`nav() + 2 < totalAssets()`), when USD3's withdraw limit for this contract is below the NAV of
    /// `shares` (drawable cash, capped by Aave USDC pool liquidity and reducible by facility borrows during an open
    /// round, less the ring fence unless this contract is bypassed, less the redemption floors), or on a source claim
    /// when canonical Morpho Blue holds less than `payout` in idle USDC.
    /// @return payout USDC paid for the shares: their NAV less `discountBps`.
    function claim(
        uint64 round,
        uint256 allocation,
        uint16 discountBps,
        address source,
        uint256 shares,
        bytes32[] calldata proof
    ) external returns (uint256 payout);

    /// @notice Allows or disallows `source` as an exit. Owner only. A source can only act on holders who set it up
    /// themselves, but it receives their payout, so allowlist only reviewed, immutable sources.
    function setSource(address source, bool allowed) external;

    /// @notice Sets the account allowed to call `openRound`; zero disables it. Owner only.
    function setRootPoster(address rootPoster) external;

    /// @notice Sets where swept spread goes. Owner only. Applies to spread already here.
    function setSpreadRecipient(address recipient) external;

    /// @notice Sets the most USDC one round's claims can redeem from USD3 in total (payouts plus spread), rounds
    /// already open included. Owner only; zero stops every claim.
    function setRoundCap(uint256 cap) external;

    /// @notice Hands ownership to `newOwner` in one step. Owner only.
    function transferOwnership(address newOwner) external;

    /// @notice Sends `amount` of `token` held here to `to`, which cannot be zero. Owner only.
    function withdraw(address token, address to, uint256 amount) external;

    /// @notice Sends all USDC held here (the accrued spread) to the spread recipient. Callable by anyone.
    function sweepSpread() external returns (uint256 amount);

    /// @notice USDC paid for `shares` at `discountBps` below their NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);

    /// @notice The OpenZeppelin StandardMerkleTree leaf for an allocation, bound to this chain and this auction, types
    /// `(uint256,address,uint64,address,uint256,uint16)`: `(chainid, auction, round, holder, allocation, discountBps)`.
    /// @dev `source` is omitted from the leaf, so entries sharing `(round, holder, allocation, discountBps)` hash to
    /// the same leaf and share one `claimedShares` counter. Merge all entries per `(holder, discountBps)` into a single
    /// leaf before building the Merkle tree.
    function leaf(uint64 round, address holder, uint256 allocation, uint16 discountBps) external view returns (bytes32);

    function owner() external view returns (address);

    function rootPoster() external view returns (address);

    function spreadRecipient() external view returns (address);

    function roundCap() external view returns (uint256);

    /// @return root The round's allocation root.
    /// @return deadline Last timestamp at which the round's leaves can be claimed.
    /// @return drawn USDC the round's claims have redeemed from USD3 so far (payouts plus spread).
    function rounds(uint64 round) external view returns (bytes32 root, uint64 deadline, uint256 drawn);

    /// @notice Shares of the allocation behind `leaf` claimed so far.
    function claimedShares(bytes32 leaf) external view returns (uint256);

    function MIN_CLAIM_SHARES() external view returns (uint256);

    /// @notice Deepest discount to NAV, in basis points, at which any claim is paid; `claim` reverts above it.
    function MAX_DISCOUNT_BPS() external view returns (uint16);

    function isSource(address source) external view returns (bool);

    function usd3() external view returns (IUSD3);

    function usdc() external view returns (IERC20);

    /// @notice Morpho Blue singleton that lends source claims their payout.
    function morpho() external view returns (address);
}
