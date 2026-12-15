// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "../../lib/openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "../../lib/openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "../../lib/openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "../../lib/openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

interface IUSD3Nav {
    function nav() external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Settles a private, discount-priced USD3 redemption book in one batch.
/// @dev Holders sign bids off-chain and keep their USD3 in their own wallet; only 3Jane sees the book before
/// settlement. A bid names its batch (the cutoff timestamp), the USD3 shares offered, and the discount to NAV the
/// holder accepts. At settlement the settler submits the bids sorted by discount, deepest first, with a USDC cap:
/// - Each bid is valid only if its signature checks out (EOA or ERC-1271) and its nonce is not cancelled.
/// - A bid's eligible size is the lesser of its signed shares, the owner's USD3 balance and its allowance to this
///   contract, read in the same transaction as the fill, so an eligible bid cannot fail to deliver.
/// - Discount levels fill deepest first. The level the cap runs out in fills pro-rata by eligible size.
/// - Each seller receives NAV at settlement less their own signed discount. NAV is `convertToAssets` after the
///   latest `report()`; settlement reverts while USD3 shows a loss that `report()` has not recognised.
/// USD3 bought goes to `sink`. USDC is pulled from the settler and paid to sellers in the same transaction.
contract USD3RedemptionAuction is AccessControl, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    /// @notice Role allowed to commit books and settle batches.
    bytes32 public constant SETTLER_ROLE = keccak256("SETTLER_ROLE");

    uint256 public constant BPS = 10_000;

    bytes32 public constant BID_TYPEHASH =
        keccak256("Bid(address owner,uint256 shares,uint16 discountBps,uint64 batch,uint256 nonce)");

    /// @notice A holder's signed offer to sell `shares` of USD3 at `discountBps` below NAV in batch `batch`.
    struct Bid {
        address owner;
        uint256 shares;
        uint16 discountBps;
        uint64 batch;
        uint256 nonce;
    }

    /// @notice A bid as submitted to `settle`, with the owner's signature over its EIP-712 digest.
    struct SignedBid {
        Bid bid;
        bytes signature;
    }

    /// @notice Reason a submitted bid did not take part in settlement.
    enum SkipReason {
        BadSignature,
        NonceCancelled,
        Unfunded
    }

    IERC20 public immutable usd3;
    IERC20 public immutable usdc;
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
    /// @notice Nonces an owner has cancelled on-chain.
    mapping(address owner => mapping(uint256 nonce => bool)) public nonceCancelled;
    /// @notice Whether an owner already took part in a batch. One bid per owner per batch.
    mapping(uint64 batch => mapping(address owner => bool)) public participated;
    /// @notice USDC a payout could not deliver (for example a blacklisted address). The owner withdraws it.
    mapping(address owner => uint256) public owedUsdc;

    event SinkSet(address indexed sink);
    event BookCommitted(uint64 indexed batch, bytes32 root);
    event NonceCancelled(address indexed owner, uint256 nonce);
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

    constructor(IERC20 _usd3, IERC20 _usdc, uint16 _tickBps, uint16 _maxDiscountBps, address _sink, address admin)
        EIP712("USD3RedemptionAuction", "1")
    {
        if (address(_usd3) == address(0) || address(_usdc) == address(0) || admin == address(0)) {
            revert ZeroAddress();
        }
        if (_tickBps == 0 || _maxDiscountBps >= BPS || _maxDiscountBps % _tickBps != 0) revert InvalidConfig();
        usd3 = _usd3;
        usdc = _usdc;
        tickBps = _tickBps;
        maxDiscountBps = _maxDiscountBps;
        _setSink(_sink);
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @notice Invalidate a signed bid on-chain. Off-chain cancellation through 3Jane is the normal path; this is
    /// the fallback that does not depend on 3Jane.
    function cancelNonce(uint256 nonce) external {
        nonceCancelled[msg.sender][nonce] = true;
        emit NonceCancelled(msg.sender, nonce);
    }

    /// @notice Withdraw USDC a settlement payout could not deliver, to any address.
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
            usd3.safeTransferFrom(b.owner, sink, fillShares[i]);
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

    /// @notice EIP-712 digest a holder signs for `bid`.
    function hashBid(Bid calldata bid) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(BID_TYPEHASH, bid.owner, bid.shares, bid.discountBps, bid.batch, bid.nonce))
        );
    }

    /// @notice USDC paid for `shares` at `discountBps` below current NAV.
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return IUSD3Nav(address(usd3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Validates ordering and shape (reverting on settler error) and returns each bid's deliverable size.
    /// Signature, cancellation and funding failures are the holder's doing, so they skip the bid instead of
    /// reverting the batch.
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

            if (!SignatureChecker.isValidSignatureNow(b.owner, hashBid(b), bids[i].signature)) {
                emit BidSkipped(batch, b.owner, b.nonce, SkipReason.BadSignature);
                continue;
            }
            if (nonceCancelled[b.owner][b.nonce]) {
                emit BidSkipped(batch, b.owner, b.nonce, SkipReason.NonceCancelled);
                continue;
            }
            uint256 size = _min(b.shares, usd3.balanceOf(b.owner), usd3.allowance(b.owner, address(this)));
            if (size == 0) {
                emit BidSkipped(batch, b.owner, b.nonce, SkipReason.Unfunded);
                continue;
            }
            eligible[i] = size;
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
