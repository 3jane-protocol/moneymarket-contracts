// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUSD3} from "./IUSD3.sol";

/// @title IUSD3RedemptionAuction
/// @notice Redeems USD3 below NAV against USDC the owner sends in advance. For each round the owner posts a Merkle root
/// of allocations `(round, owner, shares, discountBps, source)`; holders trust that root and there are no signed bids.
/// An allocation's owner claims it once and in full before the round's deadline and is paid NAV less their discount.
/// `source` is zero for USD3 in the owner's wallet, otherwise the allowlisted `IRedemptionSource` that frees it (for
/// example `USD3MorphoUnwinder` for a Morpho Blue loop).
/// The claim repays the NAV of the shares plus `REPAY_MARGIN` base units (which covers the repayment's rounding on its
/// way into USD3) to the origination borrower's MorphoCredit debt, redeems the shares from USD3
/// in the same transaction and accrues the spread (NAV less payout), which anyone can sweep to the owner-set spread
/// recipient (initially USD3, as a donation to its holders).
/// @dev The auction is upgradeable (a TransparentUpgradeableProxy): its owner runs rounds and holds the funds, and the
/// proxy's admin can replace its logic.
interface IUSD3RedemptionAuction {
    event RoundOpened(uint64 indexed round, bytes32 root, uint64 deadline);
    event SourceSet(address indexed source, bool allowed);
    event BorrowerSet(address indexed borrower);
    event SpreadRecipientSet(address indexed recipient);
    event SpreadSwept(address indexed recipient, uint256 amount);
    event OperatorSet(address indexed operator);
    event RootPosterSet(address indexed rootPoster);
    event IdleRecipientSet(address indexed recipient);
    event IdleWithdrawn(address indexed recipient, uint256 amount);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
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
    error NotOperator();
    error NotRootPoster();
    error UnknownSource();
    error ShortDelivery();
    error InvalidRound();
    error ZeroDiscount();
    error RoundAlreadyOpened();
    error ClaimPeriodOver();
    error AlreadyClaimed();
    error InvalidProof();
    error PendingLoss();
    error InsufficientFunds();

    /// @notice Sets the owner, the borrower and the root poster. Callable once, on the proxy.
    /// @param owner_ Account that allowlists sources, sets the borrower and roles, and withdraws funds.
    /// @param borrower_ MorphoCredit borrower whose debt each claim repays.
    /// @param rootPoster_ Account that opens rounds.
    function initialize(address owner_, address borrower_, address rootPoster_) external;

    /// @notice Opens `round` with its allocation `root`, claimable until `deadline` inclusive. Root poster only; a
    /// round opens once. A root cannot move funds by itself: every claim burns the claimer's USD3 and pays at most its
    /// NAV, so a wrong root misprices or misdirects the round's budget but cannot take principal.
    function openRound(uint64 round, bytes32 root, uint64 deadline) external;

    /// @notice Claims the caller's whole allocation in `round`. For a wallet allocation (`source == address(0)`) the
    /// caller must have approved this contract for `shares` of USD3 and is paid here. For a source allocation the
    /// source must be allowlisted and set up by the caller (a Morpho looper authorizes `USD3MorphoUnwinder` on Morpho
    /// Blue); the payout goes to the source, which frees the shares, delivers them here and pays the caller the rest.
    /// @dev Rejects a zero discount. Reverts unless this contract holds at least the NAV of `shares` plus
    /// `REPAY_MARGIN` (plus the payout for a source claim, which the redemption returns), and while USD3 has a loss
    /// `report()` has not recognised (`nav() + 2 < totalAssets()`). Several redemptions in one block, typically just
    /// after `report()`, can trip that check through rounding whatever the discount, so later claims in that block
    /// revert until interest accrues.
    /// @return payout USDC paid for the shares: their NAV less `discountBps`.
    function claim(uint64 round, uint256 shares, uint16 discountBps, address source, bytes32[] calldata proof)
        external
        returns (uint256 payout);

    /// @notice Allows or disallows `source` as an exit. Owner only. A source can only act on holders who set it up
    /// themselves, but it receives their payout, so allowlist only reviewed, immutable sources.
    function setSource(address source, bool allowed) external;

    /// @notice Sets the MorphoCredit borrower whose debt each claim repays. Owner only.
    function setBorrower(address borrower_) external;

    /// @notice Hands ownership to `newOwner` in one step. Owner only.
    function transferOwnership(address newOwner) external;

    /// @notice Sends `amount` of `token` held here to `to`, which cannot be zero. Owner only; cannot take USDC owed as
    /// accrued spread.
    function withdraw(address token, address to, uint256 amount) external;

    /// @notice Sends `amount` of idle USDC (funding not owed as accrued spread), such as a closed round's unclaimed
    /// funding, to the idle recipient. Operator only; the operator cannot choose the destination. Not permissionless,
    /// since pulling funding during a claim window would block claims.
    function withdrawIdle(uint256 amount) external;

    /// @notice Sets the operator allowed to call `withdrawIdle`; zero disables it. Owner only.
    function setOperator(address operator) external;

    /// @notice Sets the account allowed to call `openRound`; zero disables it. Owner only.
    function setRootPoster(address rootPoster) external;

    function rootPoster() external view returns (address);

    /// @notice Sets where `withdrawIdle` sends funds. Owner only.
    function setIdleRecipient(address recipient) external;

    function operator() external view returns (address);

    function idleRecipient() external view returns (address);

    /// @notice Sends all accrued spread to the spread recipient. Callable by anyone; the recipient is set by the owner.
    function sweepSpread() external returns (uint256 amount);

    /// @notice Sets where swept spread goes (initially USD3, as a donation to its holders). Owner only.
    function setSpreadRecipient(address recipient) external;

    function spreadRecipient() external view returns (address);

    /// @notice Spread accrued from claims and not yet swept. Never used to fund claims or withdrawn by the owner.
    function accruedSpread() external view returns (uint256);

    /// @notice USDC paid for `shares` at `discountBps` below their NAV.
    function quote(uint256 shares, uint16 discountBps) external view returns (uint256);

    /// @notice Base units of USDC each claim repays beyond the NAV of the shares it redeems.
    function REPAY_MARGIN() external view returns (uint256);

    /// @notice The OpenZeppelin StandardMerkleTree leaf for an allocation, bound to this chain and this auction, types
    /// `(uint256,address,uint64,address,uint256,uint16,address)`: `(chainid, auction, round, holder, shares,
    /// discountBps, source)`.
    function leaf(uint64 round, address holder, uint256 shares, uint16 discountBps, address source)
        external
        view
        returns (bytes32);

    function owner() external view returns (address);

    /// @notice MorphoCredit borrower whose debt each claim repays.
    function borrower() external view returns (address);

    function rounds(uint64 round) external view returns (bytes32 root, uint64 deadline);

    function claimed(bytes32 leaf) external view returns (bool);

    function usd3() external view returns (IUSD3);

    function usdc() external view returns (IERC20);

    function isSource(address source) external view returns (bool);
}
