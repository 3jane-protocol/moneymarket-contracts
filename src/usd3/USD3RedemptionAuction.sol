// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "../../lib/openzeppelin/contracts/utils/math/SafeCast.sol";
import {EnumerableSet} from "../../lib/openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IHelper} from "../interfaces/IHelper.sol";
import {IMorphoCredit} from "../interfaces/IMorpho.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3RedemptionAuction`.
/// @dev Deployed behind a TransparentUpgradeableProxy. All mutable state lives in one ERC-7201 namespace
/// (`3jane.storage.USD3RedemptionAuction`); `usd3` and `usdc` are implementation immutables.
///
/// Book: settlement takes the full bidder list sorted by (discount descending, address ascending). The strict ordering
/// rules out duplicates, and the list length must equal the active bidder count, so the settler cannot leave a bid
/// out. A wallet bid's deliverable size is the lesser of its offered shares, the owner's USD3 balance and allowance to
/// this contract; a source bid's comes from its allowlisted `IRedemptionSource`. Both are read in the same transaction
/// as the fill, and a bid with nothing deliverable is removed. Levels fill deepest discount first until the NAV of the
/// shares taken reaches
/// the cap; the level the cap runs out in fills pro-rata by deliverable size.
///
/// Cash: the round's repayment (the NAV of the shares taken) is pulled from the settler and applied to the borrower's
/// MorphoCredit debt through the protocol Helper, then the shares are redeemed from USD3 in the same transaction, so
/// the cash the repayment adds is consumed before anyone else can withdraw it. Redemption pays NAV; sellers receive NAV
/// less their discount, and the difference is sent to USD3, where the next `report()` books it as profit for the
/// holders who stay. Sending it to USD3 rather than applying it to the debt keeps the borrower from capturing it.
contract USD3RedemptionAuction is IUSD3RedemptionAuction, Initializable {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    uint256 internal constant BPS = 10_000;

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuction
    struct AuctionStorage {
        address owner;
        address settler;
        address borrower;
        uint16 tickBps;
        uint16 maxDiscountBps;
        uint64 round;
        uint128 minBidShares;
        mapping(address owner => Bid) bids;
        EnumerableSet.AddressSet bidders;
        mapping(address owner => uint256) owedUsdc;
        EnumerableSet.AddressSet sources;
        bool locked;
    }

    /// @dev A round's allocation, kept in memory to stay within the stack limit.
    struct Fills {
        uint16[] discounts;
        address[] source;
        uint256[] shares;
        uint256[] usdc;
        uint256 sharesTotal;
        uint256 usdcTotal;
        uint256 sourceUsdc;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1)) &
    /// ~bytes32(uint256(0xff))
    bytes32 internal constant AUCTION_STORAGE_LOCATION =
        0x00438b5b786fda69569a614a8f8f6caf36ce0e96315721b6a95f2a4a46a92b00;

    IERC20 internal immutable USD3;
    IERC20 internal immutable USDC;

    constructor(address usd3_, address usdc_) {
        if (usd3_ == address(0) || usdc_ == address(0)) revert ZeroAddress();
        USD3 = IERC20(usd3_);
        USDC = IERC20(usdc_);
        _disableInitializers();
    }

    /// @param owner_ Admin (the timelock): sets the settler, borrower and redemption sources, transfers ownership.
    /// @param settler_ Account that settles rounds and supplies the repayment cash.
    /// @param borrower_ MorphoCredit borrower whose debt each round's repayment is applied to.
    /// @param tickBps_ Discount granularity; every bid's discount must be a multiple of it.
    /// @param maxDiscountBps_ Largest discount a bid may carry.
    /// @param minBidShares_ Smallest bid, bounding how many bidders a round must walk.
    function initialize(
        address owner_,
        address settler_,
        address borrower_,
        uint16 tickBps_,
        uint16 maxDiscountBps_,
        uint128 minBidShares_
    ) external initializer {
        if (owner_ == address(0) || settler_ == address(0) || borrower_ == address(0)) {
            revert ZeroAddress();
        }
        if (tickBps_ == 0 || maxDiscountBps_ >= BPS || maxDiscountBps_ % tickBps_ != 0 || minBidShares_ == 0) {
            revert InvalidConfig();
        }
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.settler = settler_;
        $.borrower = borrower_;
        $.tickBps = tickBps_;
        $.maxDiscountBps = maxDiscountBps_;
        $.minBidShares = minBidShares_;
        emit AuctionInitialized(owner_, settler_, borrower_);
    }

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function placeBid(uint256 shares, uint16 discountBps, address source) external {
        AuctionStorage storage $ = _lock();
        if (shares < $.minBidShares) revert BidTooSmall();
        if (discountBps > $.maxDiscountBps || discountBps % $.tickBps != 0) revert InvalidDiscount();
        if (source != address(0)) {
            if (!$.sources.contains(source)) revert UnknownSource();
            if (discountBps > IRedemptionSource(source).maxDiscountBps()) revert InvalidDiscount();
        }
        $.bids[msg.sender] = Bid({shares: shares.toUint128(), discountBps: discountBps, source: source});
        $.bidders.add(msg.sender);
        emit BidPlaced(msg.sender, shares, discountBps, source);
        _unlock($);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function cancelBid() external {
        AuctionStorage storage $ = _lock();
        if (!$.bidders.contains(msg.sender)) revert NoBid();
        _removeBid($, msg.sender);
        emit BidCancelled(msg.sender);
        _unlock($);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function withdrawOwed(address to) external {
        if (to == address(0)) revert ZeroAddress();
        AuctionStorage storage $ = _lock();
        uint256 amount = $.owedUsdc[msg.sender];
        $.owedUsdc[msg.sender] = 0;
        USDC.safeTransfer(to, amount);
        emit OwedWithdrawn(msg.sender, to, amount);
        _unlock($);
    }

    /*//////////////////////////////////////////////////////////////
                                SETTLER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function settle(address[] calldata sortedBidders, uint256 usdcCap)
        external
        returns (uint256 sharesBurned, uint256 paidToSellers)
    {
        AuctionStorage storage $ = _lock();
        if (msg.sender != $.settler) revert NotSettler();
        if (_pendingLoss()) revert PendingLoss();
        if (sortedBidders.length != $.bidders.length()) revert IncompleteBook();
        uint64 r = ++$.round;
        uint256 sourceCount = $.sources.length();
        for (uint256 i; i < sourceCount; ++i) {
            IRedemptionSource($.sources.at(i)).prepare();
        }

        Fills memory f = _readBook($, r, sortedBidders);
        _allocate(f, usdcCap);
        sharesBurned = f.sharesTotal;
        paidToSellers = f.usdcTotal;
        if (sharesBurned == 0) {
            emit RoundSettled(r, usdcCap, 0, 0, 0, 0);
            _unlock($);
            return (0, 0);
        }

        // The repayment equals the NAV of the shares redeemed; source payouts are fronted and refunded below.
        uint256 repaid = IUSD3(address(USD3)).previewRedeem(sharesBurned);
        USDC.safeTransferFrom(msg.sender, address(this), repaid + f.sourceUsdc);

        for (uint256 i; i < sortedBidders.length; ++i) {
            if (f.shares[i] > 0) _collect($, sortedBidders[i], f.shares[i], f.usdc[i], f.source[i]);
        }

        uint256 redeemed = _repayAndRedeem($.borrower, repaid, sharesBurned);

        for (uint256 i; i < sortedBidders.length; ++i) {
            if (f.shares[i] == 0) continue;
            if (f.source[i] == address(0)) _pay($, sortedBidders[i], f.usdc[i]);
            emit BidFilled(r, sortedBidders[i], f.discounts[i], f.shares[i], f.usdc[i]);
        }

        if (f.sourceUsdc > 0) USDC.safeTransfer(msg.sender, f.sourceUsdc);
        uint256 spread = redeemed - paidToSellers;
        if (spread > 0) USDC.safeTransfer(address(USD3), spread);

        emit RoundSettled(r, usdcCap, repaid, paidToSellers, sharesBurned, spread);
        _unlock($);
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function setSettler(address settler_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (settler_ == address(0)) revert ZeroAddress();
        $.settler = settler_;
        emit SettlerSet(settler_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setBorrower(address borrower_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (borrower_ == address(0)) revert ZeroAddress();
        $.borrower = borrower_;
        emit BorrowerSet(borrower_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setSource(address source, bool allowed) external {
        AuctionStorage storage $ = _onlyOwner();
        if (source == address(0)) revert ZeroAddress();
        if (allowed) $.sources.add(source);
        else $.sources.remove(source);
        emit SourceSet(source, allowed);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function transferOwnership(address newOwner) external {
        AuctionStorage storage $ = _onlyOwner();
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred($.owner, newOwner);
        $.owner = newOwner;
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    function usd3() external view returns (address) {
        return address(USD3);
    }

    function usdc() external view returns (address) {
        return address(USDC);
    }

    function owner() external view returns (address) {
        return _storage().owner;
    }

    function settler() external view returns (address) {
        return _storage().settler;
    }

    function borrower() external view returns (address) {
        return _storage().borrower;
    }

    function isSource(address source) external view returns (bool) {
        return _storage().sources.contains(source);
    }

    function sources() external view returns (address[] memory) {
        return _storage().sources.values();
    }

    function tickBps() external view returns (uint16) {
        return _storage().tickBps;
    }

    function maxDiscountBps() external view returns (uint16) {
        return _storage().maxDiscountBps;
    }

    function minBidShares() external view returns (uint128) {
        return _storage().minBidShares;
    }

    function round() external view returns (uint64) {
        return _storage().round;
    }

    function bidOf(address owner_) external view returns (Bid memory) {
        return _storage().bids[owner_];
    }

    function bidders() external view returns (address[] memory) {
        return _storage().bidders.values();
    }

    function bidderCount() external view returns (uint256) {
        return _storage().bidders.length();
    }

    function owedUsdc(address owner_) external view returns (uint256) {
        return _storage().owedUsdc[owner_];
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return _nav(shares) * (BPS - discountBps) / BPS;
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Checks the list is the complete book in (discount desc, address asc) order and reads each bid's
    /// deliverable size into `f.shares`. Bids with nothing deliverable are removed.
    function _readBook(AuctionStorage storage $, uint64 r, address[] calldata sortedBidders)
        internal
        returns (Fills memory f)
    {
        uint256 n = sortedBidders.length;
        f.discounts = new uint16[](n);
        f.source = new address[](n);
        f.shares = new uint256[](n);
        f.usdc = new uint256[](n);
        uint256 prevDiscount = type(uint256).max;
        address prevBidder;
        for (uint256 i; i < n; ++i) {
            address bidder = sortedBidders[i];
            Bid memory b = $.bids[bidder];
            if (b.shares == 0) revert NotBidder(i);
            if (b.discountBps > prevDiscount) revert NotSorted(i);
            if (b.discountBps == prevDiscount && bidder <= prevBidder) revert DuplicateBidder(i);
            prevDiscount = b.discountBps;
            prevBidder = bidder;
            f.discounts[i] = b.discountBps;
            f.source[i] = b.source;

            uint256 size = _deliverable($, bidder, b);
            if (size == 0) {
                _removeBid($, bidder);
                emit BidRemoved(r, bidder);
            } else {
                f.shares[i] = size;
            }
        }
    }

    /// @dev Walks discount levels deepest first, measuring each level by the NAV of its deliverable shares. A level
    /// that fits under the remaining cap fills in full; the level that does not fills pro-rata by deliverable size and
    /// ends allocation. On entry `f.shares` holds deliverable sizes; on exit it holds fills, `f.usdc` the payouts.
    function _allocate(Fills memory f, uint256 usdcCap) internal view {
        uint256 n = f.discounts.length;
        uint256 remaining = usdcCap;
        uint256 start;
        while (start < n) {
            uint16 discount = f.discounts[start];
            uint256 end = start;
            uint256 levelNav;
            while (end < n && f.discounts[end] == discount) {
                if (f.shares[end] > 0) levelNav += _nav(f.shares[end]);
                ++end;
            }

            bool full = levelNav <= remaining;
            uint256 levelSpent;
            for (uint256 i = start; i < end; ++i) {
                uint256 deliverable = f.shares[i];
                if (deliverable == 0) continue;
                uint256 shares = full ? deliverable : deliverable * remaining / levelNav;
                f.shares[i] = shares;
                if (shares == 0) continue;
                f.usdc[i] = quote(shares, discount);
                f.sharesTotal += shares;
                f.usdcTotal += f.usdc[i];
                if (f.source[i] != address(0)) f.sourceUsdc += f.usdc[i];
                levelSpent += _nav(shares);
            }
            remaining = full ? remaining - levelSpent : 0;
            start = end;
        }
    }

    /// @dev Reduces the bid and brings the shares into this contract. A wallet fill pulls them from the bidder. A
    /// source fill approves the bidder's payout to the source, has it deliver, and checks the shares arrived.
    function _collect(AuctionStorage storage $, address bidder, uint256 shares, uint256 usdcOut, address source)
        internal
    {
        Bid storage b = $.bids[bidder];
        b.shares -= shares.toUint128();
        if (b.shares == 0) _removeBid($, bidder);

        if (source == address(0)) {
            USD3.safeTransferFrom(bidder, address(this), shares);
            return;
        }
        uint256 before = USD3.balanceOf(address(this));
        USDC.forceApprove(source, usdcOut);
        IRedemptionSource(source).deliver(bidder, shares, usdcOut);
        USDC.forceApprove(source, 0);
        if (USD3.balanceOf(address(this)) - before != shares) revert ShortDelivery(source);
    }

    /// @dev Applies `repaid` to the borrower's MorphoCredit debt through the protocol Helper, then redeems `shares`
    /// with no loss tolerance. Returns the USDC the redemption paid.
    function _repayAndRedeem(address borrower_, uint256 repaid, uint256 shares) internal returns (uint256 redeemed) {
        IUSD3 usd3_ = IUSD3(address(USD3));
        address helper = IMorphoCredit(address(usd3_.morphoCredit())).helper();
        USDC.forceApprove(helper, repaid);
        IHelper(helper).repay(usd3_.marketParams(), repaid, borrower_, "");
        USDC.forceApprove(helper, 0);
        redeemed = usd3_.redeem(shares, address(this), address(this), 0);
    }

    function _pay(AuctionStorage storage $, address bidder, uint256 usdcOut) internal {
        if (usdcOut > 0 && !USDC.trySafeTransfer(bidder, usdcOut)) {
            $.owedUsdc[bidder] += usdcOut;
            emit PayoutDeferred(bidder, usdcOut);
        }
    }

    /// @dev Shares deliverable now: a wallet bid is bounded by balance and allowance to this contract; a source bid by
    /// what its source reports (zero once the source is no longer allowlisted).
    function _deliverable(AuctionStorage storage $, address bidder, Bid memory b) internal view returns (uint256) {
        if (b.source == address(0)) {
            return _min(b.shares, USD3.balanceOf(bidder), USD3.allowance(bidder, address(this)));
        }
        if (!$.sources.contains(b.source)) return 0;
        return IRedemptionSource(b.source).deliverable(bidder, b.shares, b.discountBps);
    }

    function _removeBid(AuctionStorage storage $, address bidder) internal {
        delete $.bids[bidder];
        $.bidders.remove(bidder);
    }

    /// @dev Reentrancy lock for every entrypoint that changes the book or moves funds; sources are called mid-settle.
    function _lock() internal returns (AuctionStorage storage $) {
        $ = _storage();
        if ($.locked) revert Reentrancy();
        $.locked = true;
    }

    function _unlock(AuctionStorage storage $) internal {
        $.locked = false;
    }

    function _onlyOwner() internal view returns (AuctionStorage storage $) {
        $ = _storage();
        if (msg.sender != $.owner) revert NotOwner();
    }

    function _nav(uint256 shares) internal view returns (uint256) {
        return IUSD3(address(USD3)).convertToAssets(shares);
    }

    /// @dev Same predicate as USD3's internal pending-loss check: live NAV below recorded totalAssets means a loss
    /// that `report()` has not recognised, and pricing against the higher totalAssets would overpay sellers.
    function _pendingLoss() internal view returns (bool) {
        IUSD3 v = IUSD3(address(USD3));
        return v.nav() + 2 < v.totalAssets();
    }

    function _storage() internal pure returns (AuctionStorage storage $) {
        assembly {
            $.slot := AUCTION_STORAGE_LOCATION
        }
    }

    function _min(uint256 a, uint256 b, uint256 c) internal pure returns (uint256 m) {
        m = a < b ? a : b;
        if (c < m) m = c;
    }
}
