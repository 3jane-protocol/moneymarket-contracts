// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "../../lib/openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "../../lib/openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {SignatureChecker} from "../../lib/openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

interface IUSD3Nav {
    function nav() external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @dev The subset of Uniswap Permit2's SignatureTransfer interface this contract uses.
interface IPermit2 {
    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct SignatureTransferDetails {
        address to;
        uint256 requestedAmount;
    }

    function permitWitnessTransferFrom(
        PermitTransferFrom calldata permit,
        SignatureTransferDetails calldata transferDetails,
        address owner,
        bytes32 witness,
        string calldata witnessTypeString,
        bytes calldata signature
    ) external;

    function nonceBitmap(address owner, uint256 wordPos) external view returns (uint256);

    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Settles a private, discount-priced USD3 redemption book in one batch.
/// @dev Holders sign bids off-chain as Permit2 witness transfers: one signature authorizes moving up to the bid's
/// USD3 amount and carries the bid's discount and batch as the witness. Nothing about a bid's size or discount is
/// on-chain before settlement. A holder's only on-chain step is a one-time USD3 approval to Permit2, which is not
/// specific to this contract. USD3 stays in the holder's wallet until it fills.
///
/// At settlement the settler submits the batch's bids sorted by discount, deepest first, with a USDC cap:
/// - A bid takes part only if its Permit2 signature verifies (EOA or ERC-1271), its deadline has not passed and its
///   Permit2 nonce is unused.
/// - Its eligible size is the lesser of the signed amount, the owner's USD3 balance and the owner's USD3 allowance to
///   Permit2, read in the same transaction as the fill.
/// - Discount levels fill deepest first; the level the cap runs out in fills pro-rata by eligible size.
/// - Each seller receives NAV at settlement less their own signed discount. NAV is `convertToAssets` after the
///   latest `report()`; settlement reverts while USD3 shows a loss that `report()` has not recognised.
/// USD3 bought goes to `sink`. USDC is pulled from the settler and paid to sellers in the same transaction.
contract USD3RedemptionAuction is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Role allowed to commit books and settle batches.
    bytes32 public constant SETTLER_ROLE = keccak256("SETTLER_ROLE");

    uint256 public constant BPS = 10_000;

    /// @notice EIP-712 type of the witness a holder signs inside their Permit2 transfer.
    string public constant WITNESS_TYPE_STRING =
        "Bid witness)Bid(uint16 discountBps,uint64 batch)TokenPermissions(address token,uint256 amount)";
    bytes32 public constant BID_TYPEHASH = keccak256("Bid(uint16 discountBps,uint64 batch)");
    bytes32 internal constant TOKEN_PERMISSIONS_TYPEHASH = keccak256("TokenPermissions(address token,uint256 amount)");
    bytes32 internal constant PERMIT_WITNESS_TRANSFER_FROM_TYPEHASH = keccak256(
        abi.encodePacked(
            "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,",
            WITNESS_TYPE_STRING
        )
    );

    /// @notice A holder's signed offer to sell up to `shares` USD3 at `discountBps` below NAV in batch `batch`.
    /// @dev `shares`, `nonce` and `deadline` are the Permit2 transfer fields; `discountBps` and `batch` are the
    /// witness. The token is always USD3.
    struct Bid {
        address owner;
        uint256 shares;
        uint16 discountBps;
        uint64 batch;
        uint256 nonce;
        uint256 deadline;
    }

    /// @notice A bid as submitted to `settle`, with the owner's Permit2 signature.
    struct SignedBid {
        Bid bid;
        bytes signature;
    }

    /// @notice Reason a submitted bid did not take part in settlement.
    enum SkipReason {
        BadSignature,
        Expired,
        NonceUsed,
        Unfunded
    }

    IERC20 public immutable usd3;
    IERC20 public immutable usdc;
    IPermit2 public immutable permit2;
    /// @notice Discount granularity: every bid's discount must be a multiple of this.
    uint16 public immutable tickBps;
    /// @notice Largest discount a bid may carry.
    uint16 public immutable maxDiscountBps;

    /// @notice Receiver of the USD3 bought at settlement.
    address public sink;
    /// @notice Latest batch settled. Batches settle in strictly increasing order.
    uint64 public lastSettledBatch;

    /// @notice Merkle root of every bid 3Jane received for a batch, committed at cutoff before settlement.
    mapping(uint64 batch => bytes32) public bookRoot;
    /// @notice Whether an owner already took part in a batch. One bid per owner per batch.
    mapping(uint64 batch => mapping(address owner => bool)) public participated;
    /// @notice USDC a payout could not deliver (for example a blacklisted address). The owner withdraws it.
    mapping(address owner => uint256) public owedUsdc;

    event SinkSet(address indexed sink);
    event BookCommitted(uint64 indexed batch, bytes32 root);
    event BidFilled(
        uint64 indexed batch,
        address indexed owner,
        uint256 nonce,
        uint16 discountBps,
        uint256 sharesSold,
        uint256 usdcPaid
    );
    event BidSkipped(uint64 indexed batch, address indexed owner, uint256 nonce, SkipReason reason);
    event BatchSettled(uint64 indexed batch, uint256 usdcCap, uint256 usdcSpent, uint256 sharesBought);
    event PayoutDeferred(address indexed owner, uint256 usdc);
    event OwedWithdrawn(address indexed owner, address indexed to, uint256 usdc);

    error ZeroAddress();
    error InvalidConfig();
    error BatchNotClosed();
    error BatchAlreadySettled();
    error BookNotCommitted();
    error BookAlreadyCommitted();
    error WrongBatch(uint256 index);
    error InvalidDiscount(uint256 index);
    error NotSorted(uint256 index);
    error DuplicateOwner(uint256 index);
    error PendingLoss();

    constructor(
        IERC20 _usd3,
        IERC20 _usdc,
        IPermit2 _permit2,
        uint16 _tickBps,
        uint16 _maxDiscountBps,
        address _sink,
        address admin
    ) {
        if (
            address(_usd3) == address(0) || address(_usdc) == address(0) || address(_permit2) == address(0)
                || admin == address(0)
        ) revert ZeroAddress();
        if (_tickBps == 0 || _maxDiscountBps >= BPS || _maxDiscountBps % _tickBps != 0) revert InvalidConfig();
        usd3 = _usd3;
        usdc = _usdc;
        permit2 = _permit2;
        tickBps = _tickBps;
        maxDiscountBps = _maxDiscountBps;
        _setSink(_sink);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @notice Withdraw USDC a settlement payout could not deliver, to any address.
    /// @dev Holders cancel a signed bid through Permit2 (`invalidateUnorderedNonces`), not through this contract.
    function withdrawOwed(address to) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = owedUsdc[msg.sender];
        owedUsdc[msg.sender] = 0;
        usdc.safeTransfer(to, amount);
        emit OwedWithdrawn(msg.sender, to, amount);
    }

    /*//////////////////////////////////////////////////////////////
                               SETTLEMENT
    //////////////////////////////////////////////////////////////*/

    /// @notice Commit the Merkle root of the full bid book for `batch` once its cutoff has passed. The root lets
    /// anyone check, after the book is published, that settlement used every bid received.
    function commitBook(uint64 batch, bytes32 root) external onlyRole(SETTLER_ROLE) {
        if (block.timestamp < batch) revert BatchNotClosed();
        if (batch <= lastSettledBatch) revert BatchAlreadySettled();
        if (bookRoot[batch] != bytes32(0)) revert BookAlreadyCommitted();
        bookRoot[batch] = root;
        emit BookCommitted(batch, root);
    }

    /// @notice Settle `batch` against `bids`, spending at most `usdcCap` USDC pulled from the caller.
    /// @param bids The batch's bids sorted by discount, deepest first, at most one per owner.
    /// @return spent USDC paid to sellers.
    /// @return bought USD3 shares delivered to `sink`.
    function settle(uint64 batch, SignedBid[] calldata bids, uint256 usdcCap)
        external
        onlyRole(SETTLER_ROLE)
        nonReentrant
        returns (uint256 spent, uint256 bought)
    {
        if (block.timestamp < batch) revert BatchNotClosed();
        if (batch <= lastSettledBatch) revert BatchAlreadySettled();
        if (bookRoot[batch] == bytes32(0)) revert BookNotCommitted();
        if (_pendingLoss()) revert PendingLoss();
        lastSettledBatch = batch;

        uint256[] memory eligible = _eligibleShares(batch, bids);
        (uint256[] memory fillShares, uint256[] memory fillUsdc) = _allocate(bids, eligible, usdcCap);

        for (uint256 i; i < bids.length; ++i) {
            spent += fillUsdc[i];
            bought += fillShares[i];
        }
        if (spent > 0) usdc.safeTransferFrom(msg.sender, address(this), spent);

        for (uint256 i; i < bids.length; ++i) {
            if (fillShares[i] == 0) continue;
            Bid calldata b = bids[i].bid;
            _pull(b, bids[i].signature, fillShares[i]);
            if (fillUsdc[i] > 0 && !usdc.trySafeTransfer(b.owner, fillUsdc[i])) {
                owedUsdc[b.owner] += fillUsdc[i];
                emit PayoutDeferred(b.owner, fillUsdc[i]);
            }
            emit BidFilled(batch, b.owner, b.nonce, b.discountBps, fillShares[i], fillUsdc[i]);
        }

        emit BatchSettled(batch, usdcCap, spent, bought);
    }

    /*//////////////////////////////////////////////////////////////
                                 ADMIN
    //////////////////////////////////////////////////////////////*/

    function setSink(address _sink) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setSink(_sink);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice The Permit2 EIP-712 digest a holder signs for `bid`, with this contract as the spender.
    function hashBid(Bid calldata bid) public view returns (bytes32) {
        bytes32 tokenPermissions = keccak256(abi.encode(TOKEN_PERMISSIONS_TYPEHASH, address(usd3), bid.shares));
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_WITNESS_TRANSFER_FROM_TYPEHASH,
                tokenPermissions,
                address(this),
                bid.nonce,
                bid.deadline,
                _witness(bid)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), structHash));
    }

    /// @notice USDC paid for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return IUSD3Nav(address(usd3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Validates ordering and shape (reverting on settler error) and returns each bid's deliverable size.
    /// Signature, expiry, nonce and funding failures are the holder's doing, so they skip the bid instead of
    /// reverting the batch. The signature is checked here with the same EOA/ERC-1271 split Permit2 applies, so a
    /// bid that reaches the transfer step does not revert it.
    function _eligibleShares(uint64 batch, SignedBid[] calldata bids) internal returns (uint256[] memory eligible) {
        eligible = new uint256[](bids.length);
        uint256 prevDiscount = type(uint256).max;
        for (uint256 i; i < bids.length; ++i) {
            Bid calldata b = bids[i].bid;
            if (b.batch != batch) revert WrongBatch(i);
            if (b.discountBps > maxDiscountBps || b.discountBps % tickBps != 0) revert InvalidDiscount(i);
            if (b.discountBps > prevDiscount) revert NotSorted(i);
            prevDiscount = b.discountBps;
            if (participated[batch][b.owner]) revert DuplicateOwner(i);
            participated[batch][b.owner] = true;

            SkipReason reason;
            bool skip = true;
            if (!SignatureChecker.isValidSignatureNow(b.owner, hashBid(b), bids[i].signature)) {
                reason = SkipReason.BadSignature;
            } else if (block.timestamp > b.deadline) {
                reason = SkipReason.Expired;
            } else if (_nonceUsed(b.owner, b.nonce)) {
                reason = SkipReason.NonceUsed;
            } else {
                uint256 size = _min(b.shares, usd3.balanceOf(b.owner), usd3.allowance(b.owner, address(permit2)));
                if (size == 0) {
                    reason = SkipReason.Unfunded;
                } else {
                    eligible[i] = size;
                    skip = false;
                }
            }
            if (skip) emit BidSkipped(batch, b.owner, b.nonce, reason);
        }
    }

    /// @dev Walks discount levels deepest first. A level that fits under the remaining cap fills in full; the level
    /// that does not fills pro-rata by eligible size and ends allocation. Every amount rounds down, so the total
    /// paid never exceeds the cap.
    function _allocate(SignedBid[] calldata bids, uint256[] memory eligible, uint256 usdcCap)
        internal
        view
        returns (uint256[] memory fillShares, uint256[] memory fillUsdc)
    {
        uint256 n = bids.length;
        fillShares = new uint256[](n);
        fillUsdc = new uint256[](n);
        uint256 remaining = usdcCap;

        uint256 start;
        while (start < n && remaining > 0) {
            uint16 discount = bids[start].bid.discountBps;
            uint256 end = start;
            uint256 levelCost;
            while (end < n && bids[end].bid.discountBps == discount) {
                if (eligible[end] > 0) levelCost += quote(eligible[end], discount);
                ++end;
            }

            if (levelCost > 0) {
                bool full = levelCost <= remaining;
                uint256 levelSpent;
                for (uint256 i = start; i < end; ++i) {
                    if (eligible[i] == 0) continue;
                    uint256 shares = full ? eligible[i] : eligible[i] * remaining / levelCost;
                    if (shares == 0) continue;
                    uint256 paid = quote(shares, discount);
                    fillShares[i] = shares;
                    fillUsdc[i] = paid;
                    levelSpent += paid;
                }
                remaining = full ? remaining - levelSpent : 0;
            }
            start = end;
        }
    }

    /// @dev Moves `amount` USD3 from the bid's owner to `sink` under the owner's Permit2 signature.
    function _pull(Bid calldata b, bytes calldata signature, uint256 amount) internal {
        permit2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom({
                permitted: IPermit2.TokenPermissions({token: address(usd3), amount: b.shares}),
                nonce: b.nonce,
                deadline: b.deadline
            }),
            IPermit2.SignatureTransferDetails({to: sink, requestedAmount: amount}),
            b.owner,
            _witness(b),
            WITNESS_TYPE_STRING,
            signature
        );
    }

    function _witness(Bid calldata bid) internal pure returns (bytes32) {
        return keccak256(abi.encode(BID_TYPEHASH, bid.discountBps, bid.batch));
    }

    /// @dev Permit2 unordered nonces: bit `nonce & 255` of word `nonce >> 8`.
    function _nonceUsed(address owner, uint256 nonce) internal view returns (bool) {
        return (permit2.nonceBitmap(owner, nonce >> 8) >> (nonce & 0xff)) & 1 == 1;
    }

    function _setSink(address _sink) internal {
        if (_sink == address(0)) revert ZeroAddress();
        sink = _sink;
        emit SinkSet(_sink);
    }

    /// @dev Same predicate as USD3's internal pending-loss check: live NAV below recorded totalAssets means a loss
    /// that `report()` has not recognised, and pricing against the higher totalAssets would overpay sellers.
    function _pendingLoss() internal view returns (bool) {
        IUSD3Nav v = IUSD3Nav(address(usd3));
        return v.nav() + 2 < v.totalAssets();
    }

    function _min(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 m) {
        m = a < b ? a : b;
        if (c < m) m = c;
    }
}
