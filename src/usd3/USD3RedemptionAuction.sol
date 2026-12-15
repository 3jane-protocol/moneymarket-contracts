// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "../../lib/openzeppelin/contracts/utils/math/SafeCast.sol";
import {EnumerableSet} from "../../lib/openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";
import {IUSD3MorphoLoopAdapter} from "./interfaces/IUSD3MorphoLoopAdapter.sol";

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3RedemptionAuction`.
/// @dev Deployed behind a TransparentUpgradeableProxy. All mutable state lives in one ERC-7201 namespace
/// (`3jane.storage.USD3RedemptionAuction`); `usd3` and `usdc` are implementation immutables.
///
/// Settlement takes the full bidder list sorted by (discount descending, address ascending). The strict ordering
/// rules out duplicates, and the list length must equal the active bidder count, so the settler cannot leave a bid
/// out. Each bid's deliverable size is the lesser of its offered shares, the owner's USD3 balance and the owner's
/// allowance to this contract, read in the same transaction as the fill; a bid with nothing deliverable is removed.
/// A Morpho bid's deliverable size comes from the Morpho adapter instead, which unwinds the holder's position for each
/// fill. Levels fill deepest discount first and the level the cap runs out in fills pro-rata by deliverable size.
contract USD3RedemptionAuction is IUSD3RedemptionAuction, Initializable {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using EnumerableSet for EnumerableSet.AddressSet;

    uint256 internal constant BPS = 10_000;

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuction
    struct AuctionStorage {
        address owner;
        address settler;
        address sink;
        uint16 tickBps;
        uint16 maxDiscountBps;
        uint64 round;
        uint128 minBidShares;
        mapping(address owner => Bid) bids;
        EnumerableSet.AddressSet bidders;
        mapping(address owner => uint256) owedUsdc;
        address morphoAdapter;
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

    /// @param owner_ Admin (the timelock): sets the settler and sink, transfers ownership.
    /// @param settler_ Account that settles rounds and funds them with USDC.
    /// @param sink_ Receiver of the USD3 bought at settlement.
    /// @param tickBps_ Discount granularity; every bid's discount must be a multiple of it.
    /// @param maxDiscountBps_ Largest discount a bid may carry.
    /// @param minBidShares_ Smallest bid, bounding how many bidders a round must walk.
    function initialize(
        address owner_,
        address settler_,
        address sink_,
        uint16 tickBps_,
        uint16 maxDiscountBps_,
        uint128 minBidShares_
    ) external initializer {
        if (owner_ == address(0) || settler_ == address(0) || sink_ == address(0)) {
            revert ZeroAddress();
        }
        if (tickBps_ == 0 || maxDiscountBps_ >= BPS || maxDiscountBps_ % tickBps_ != 0 || minBidShares_ == 0) {
            revert InvalidConfig();
        }
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.settler = settler_;
        $.sink = sink_;
        $.tickBps = tickBps_;
        $.maxDiscountBps = maxDiscountBps_;
        $.minBidShares = minBidShares_;
        emit AuctionInitialized(owner_, settler_, sink_);
    }

    /*//////////////////////////////////////////////////////////////
                                HOLDERS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function placeBid(uint256 shares, uint16 discountBps) external {
        _placeBid(_storage(), shares, discountBps, false);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function placeMorphoBid(uint256 shares, uint16 discountBps) external {
        AuctionStorage storage $ = _storage();
        address adapter = $.morphoAdapter;
        if (adapter == address(0)) revert MorphoBidsDisabled();
        if (discountBps > IUSD3MorphoLoopAdapter(adapter).maxDiscountBps()) revert InvalidDiscount();
        _placeBid($, shares, discountBps, true);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function cancelBid() external {
        AuctionStorage storage $ = _storage();
        if (!$.bidders.contains(msg.sender)) revert NoBid();
        _removeBid($, msg.sender);
        emit BidCancelled(msg.sender);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function withdrawOwed(address to) external {
        if (to == address(0)) revert ZeroAddress();
        AuctionStorage storage $ = _storage();
        uint256 amount = $.owedUsdc[msg.sender];
        $.owedUsdc[msg.sender] = 0;
        USDC.safeTransfer(to, amount);
        emit OwedWithdrawn(msg.sender, to, amount);
    }

    /*//////////////////////////////////////////////////////////////
                                SETTLER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function settle(address[] calldata sortedBidders, uint256 usdcCap)
        external
        returns (uint256 spent, uint256 bought)
    {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.settler) revert NotSettler();
        if (_pendingLoss()) revert PendingLoss();
        if (sortedBidders.length != $.bidders.length()) revert IncompleteBook();
        uint64 r = ++$.round;
        address adapter = $.morphoAdapter;
        if (adapter != address(0)) IUSD3MorphoLoopAdapter(adapter).accrueInterest();

        (uint16[] memory discounts, uint256[] memory eligible) = _readBook($, r, sortedBidders);
        (uint256[] memory fillShares, uint256[] memory fillUsdc) = _allocate(discounts, eligible, usdcCap);

        for (uint256 i; i < sortedBidders.length; ++i) {
            spent += fillUsdc[i];
            bought += fillShares[i];
        }
        if (spent > 0) USDC.safeTransferFrom(msg.sender, address(this), spent);

        for (uint256 i; i < sortedBidders.length; ++i) {
            if (fillShares[i] == 0) continue;
            _fill($, adapter, sortedBidders[i], fillShares[i], fillUsdc[i]);
            emit BidFilled(r, sortedBidders[i], discounts[i], fillShares[i], fillUsdc[i]);
        }

        emit RoundSettled(r, usdcCap, spent, bought);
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
    function setSink(address sink_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (sink_ == address(0)) revert ZeroAddress();
        $.sink = sink_;
        emit SinkSet(sink_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setMorphoAdapter(address adapter) external {
        AuctionStorage storage $ = _onlyOwner();
        if (adapter != address(0) && IUSD3MorphoLoopAdapter(adapter).auction() != address(this)) {
            revert InvalidAdapter();
        }
        $.morphoAdapter = adapter;
        emit MorphoAdapterSet(adapter);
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

    function morphoAdapter() external view returns (address) {
        return _storage().morphoAdapter;
    }

    function settler() external view returns (address) {
        return _storage().settler;
    }

    function sink() external view returns (address) {
        return _storage().sink;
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
        return IUSD3(address(USD3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Checks the list is the complete book in (discount desc, address asc) order, and reads each bid's
    /// deliverable size. Bids with nothing deliverable are removed.
    function _readBook(AuctionStorage storage $, uint64 r, address[] calldata sortedBidders)
        internal
        returns (uint16[] memory discounts, uint256[] memory eligible)
    {
        uint256 n = sortedBidders.length;
        discounts = new uint16[](n);
        eligible = new uint256[](n);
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
            discounts[i] = b.discountBps;

            uint256 size = _deliverable($, bidder, b);
            if (size == 0) {
                _removeBid($, bidder);
                emit BidRemoved(r, bidder);
            } else {
                eligible[i] = size;
            }
        }
    }

    /// @dev Walks discount levels deepest first. A level that fits under the remaining cap fills in full; the level
    /// that does not fills pro-rata by deliverable size and ends allocation. Every amount rounds down, so the total
    /// paid never exceeds the cap.
    function _allocate(uint16[] memory discounts, uint256[] memory eligible, uint256 usdcCap)
        internal
        view
        returns (uint256[] memory fillShares, uint256[] memory fillUsdc)
    {
        uint256 n = discounts.length;
        fillShares = new uint256[](n);
        fillUsdc = new uint256[](n);
        uint256 remaining = usdcCap;

        uint256 start;
        while (start < n && remaining > 0) {
            uint16 discount = discounts[start];
            uint256 end = start;
            uint256 levelCost;
            while (end < n && discounts[end] == discount) {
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

    function _placeBid(AuctionStorage storage $, uint256 shares, uint16 discountBps, bool fromMorpho) internal {
        if (shares < $.minBidShares) revert BidTooSmall();
        if (discountBps > $.maxDiscountBps || discountBps % $.tickBps != 0) revert InvalidDiscount();
        $.bids[msg.sender] = Bid({shares: shares.toUint128(), discountBps: discountBps, fromMorpho: fromMorpho});
        $.bidders.add(msg.sender);
        emit BidPlaced(msg.sender, shares, discountBps, fromMorpho);
    }

    /// @dev Shares deliverable now: a wallet bid is bounded by balance and allowance to this contract; a Morpho bid by
    /// what the adapter can unwind (zero when no adapter is set).
    function _deliverable(AuctionStorage storage $, address bidder, Bid memory b) internal view returns (uint256) {
        if (!b.fromMorpho) return _min(b.shares, USD3.balanceOf(bidder), USD3.allowance(bidder, address(this)));
        address adapter = $.morphoAdapter;
        if (adapter == address(0)) return 0;
        return IUSD3MorphoLoopAdapter(adapter).deliverable(bidder, b.shares, b.discountBps);
    }

    /// @dev Reduces the bid, then delivers: a wallet fill moves USD3 to the sink and pays the bidder; a Morpho fill
    /// hands the USDC to the adapter, which repays the bidder's debt, withdraws the collateral to the sink and pays
    /// the bidder the rest.
    function _fill(AuctionStorage storage $, address adapter, address bidder, uint256 shares, uint256 usdcOut)
        internal
    {
        Bid storage b = $.bids[bidder];
        bool fromMorpho = b.fromMorpho;
        b.shares -= shares.toUint128();
        if (b.shares == 0) _removeBid($, bidder);

        if (fromMorpho) {
            USDC.forceApprove(adapter, usdcOut);
            IUSD3MorphoLoopAdapter(adapter).unwind(bidder, shares, usdcOut, $.sink);
            return;
        }
        USD3.safeTransferFrom(bidder, $.sink, shares);
        if (usdcOut > 0 && !USDC.trySafeTransfer(bidder, usdcOut)) {
            $.owedUsdc[bidder] += usdcOut;
            emit PayoutDeferred(bidder, usdcOut);
        }
    }

    function _removeBid(AuctionStorage storage $, address bidder) internal {
        delete $.bids[bidder];
        $.bidders.remove(bidder);
    }

    function _onlyOwner() internal view returns (AuctionStorage storage $) {
        $ = _storage();
        if (msg.sender != $.owner) revert NotOwner();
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
