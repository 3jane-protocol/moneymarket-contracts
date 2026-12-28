// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUSD3} from "./IUSD3.sol";
import {IMorphoBlueFlashLoanCallback} from "./IMorphoBlueFlashLoan.sol";

/// @title IUSD3RedemptionAuctionV2
/// @notice Redeems USD3 below NAV out of USD3's own cash; the auction holds no funding. For each round the root poster
/// posts a Merkle root of allocations `(round, owner, shares, discountBps, source)`; holders trust that root and there
/// are no signed bids. An allocation's owner claims it once and in full before the round's deadline and is paid NAV
/// less their discount. `source` is zero for USD3 in the owner's wallet, otherwise the allowlisted
/// `IRedemptionSource` that frees it (for example `USD3MorphoUnwinder` for a Morpho Blue loop).
///
/// A claim withdraws the payout from USD3 against the claimer's shares, burning only the shares the payout is worth.
/// The rest of the shares, the spread (NAV less payout), stay here as USD3 until anyone sweeps them to the owner-set
/// spread recipient. A source claim flash-borrows the payout from Morpho Blue to hand to the source, which frees the
/// shares, and repays the flash loan from the withdrawal, so no claim needs USDC held here.
///
/// Claims draw USD3's cash, including cash its ring fence reserves for origination when this contract is on USD3's
/// ring-fence bypass list, without repaying any debt. The owner-set `roundPayoutCap` bounds what one round can draw.
/// @dev The auction is upgradeable (a TransparentUpgradeableProxy): its owner sets roles, sources and the cap, and the
/// proxy's admin can replace its logic.
interface IUSD3RedemptionAuctionV2 is IMorphoBlueFlashLoanCallback {
    event RoundOpened(uint64 indexed round, bytes32 root, uint64 deadline);
    event SourceSet(address indexed source, bool allowed);
    event RootPosterSet(address indexed rootPoster);
    event SpreadRecipientSet(address indexed recipient);
    event RoundPayoutCapSet(uint256 cap);
    event SpreadSwept(address indexed recipient, uint256 shares);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    /// @param spread USD3 shares the claim left here: `shares` less the shares the payout burned.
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
    error UnknownSource();
    error ShortDelivery();
    error InvalidRound();
    error RoundAlreadyOpened();
    error ClaimPeriodOver();
    error AlreadyClaimed();
    error InvalidProof();
    error InvalidDiscount();
    error PendingLoss();
    error RoundCapExceeded();
    error UnexpectedCallback();

    /// @notice Sets the owner, the root poster, the spread recipient and the per-round payout cap. Callable once, on
    /// the proxy.
    function initialize(address owner_, address rootPoster_, address spreadRecipient_, uint256 roundPayoutCap_) external;

    /// @notice Opens `round` with its allocation `root`, claimable until `deadline` inclusive. Root poster only; a
    /// round opens once. A root cannot take principal: every claim burns the claimer's USD3 and pays at most its NAV.
    /// It can direct up to `roundPayoutCap` of USD3's cash to its allocations.
    function openRound(uint64 round, bytes32 root, uint64 deadline) external;

    /// @notice Claims the caller's whole allocation in `round`. For a wallet allocation (`source == address(0)`) the
    /// caller must have approved this contract for `shares` of USD3, and USD3 pays the caller directly. For a source
    /// allocation the source must be allowlisted and set up by the caller (a Morpho looper authorizes the unwinder on
    /// Morpho Blue); the payout goes to the source, which frees the shares, delivers them here and pays the caller the
    /// rest.
    /// @dev Reverts if the round's payouts would exceed `roundPayoutCap`, while USD3 has a loss `report()` has not
    /// recognised (`nav() + 2 < totalAssets()`), and when USD3's withdraw limit for this contract is below the payout
    /// (drawable cash, less the ring fence unless this contract is bypassed, less the redemption floors).
    /// @return payout USDC paid for the shares: their NAV less `discountBps`.
    function claim(uint64 round, uint256 shares, uint16 discountBps, address source, bytes32[] calldata proof)
        external
        returns (uint256 payout);

    /// @notice Allows or disallows `source` as an exit. Owner only. A source can only act on holders who set it up
    /// themselves, but it receives their payout, so allowlist only reviewed, immutable sources.
    function setSource(address source, bool allowed) external;

    /// @notice Sets the account allowed to call `openRound`; zero disables it. Owner only.
    function setRootPoster(address rootPoster) external;

    /// @notice Sets where swept spread goes. Owner only. Applies to spread already here.
    function setSpreadRecipient(address recipient) external;

    /// @notice Sets the most USDC one round's claims can pay out in total, rounds already open included. Owner only;
    /// zero stops every claim.
    function setRoundPayoutCap(uint256 cap) external;

    /// @notice Hands ownership to `newOwner` in one step. Owner only.
    function transferOwnership(address newOwner) external;

    /// @notice Sends `amount` of `token` held here to `to`, which cannot be zero. Owner only.
    function withdraw(address token, address to, uint256 amount) external;

    /// @notice Sends all USD3 held here (the accrued spread) to the spread recipient. Callable by anyone.
    function sweepSpread() external returns (uint256 shares);

    /// @notice USDC paid for `shares` at `discountBps` below their NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);

    /// @notice The OpenZeppelin StandardMerkleTree leaf for an allocation, bound to this chain and this auction, types
    /// `(uint256,address,uint64,address,uint256,uint16,address)`: `(chainid, auction, round, holder, shares,
    /// discountBps, source)`.
    function leaf(uint64 round, address holder, uint256 shares, uint16 discountBps, address source)
        external
        view
        returns (bytes32);

    function owner() external view returns (address);

    function rootPoster() external view returns (address);

    function spreadRecipient() external view returns (address);

    function roundPayoutCap() external view returns (uint256);

    /// @return root The round's allocation root.
    /// @return deadline Last timestamp at which the round's leaves can be claimed.
    /// @return paid USDC the round's claims have paid out so far.
    function rounds(uint64 round) external view returns (bytes32 root, uint64 deadline, uint256 paid);

    function claimed(bytes32 leaf) external view returns (bool);

    function isSource(address source) external view returns (bool);

    function usd3() external view returns (IUSD3);

    function usdc() external view returns (IERC20);

    /// @notice Morpho Blue singleton that lends source claims their payout.
    function morpho() external view returns (address);
}
