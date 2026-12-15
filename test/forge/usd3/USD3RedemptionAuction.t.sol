// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./utils/Setup.sol";
import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Initializable} from "../../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {
    TransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

contract USD3RedemptionAuctionTest is Setup {
    IUSD3RedemptionAuction internal auction;
    IERC20 internal usd3;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal sink = makeAddr("sink");

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal charlie = makeAddr("charlie");
    address internal dave = makeAddr("dave");

    uint256 internal constant SHARES = 4_000_000e6;
    uint128 internal constant MIN_BID = 1_000e6;

    function setUp() public override {
        super.setUp();
        usd3 = IERC20(address(strategy));

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        bytes memory init = abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, sink, 25, 1_000, MIN_BID));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));

        _fundHolder(alice);
        _fundHolder(bob);
        _fundHolder(charlie);
        _fundHolder(dave);

        deal(address(underlyingAsset), settler, 100_000_000e6);
        vm.prank(settler);
        underlyingAsset.approve(address(auction), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                           PROXY AND STORAGE
    //////////////////////////////////////////////////////////////*/

    function test_initializesBehindProxy() public view {
        assertEq(auction.owner(), admin);
        assertEq(auction.settler(), settler);
        assertEq(auction.sink(), sink);
        assertEq(auction.tickBps(), 25);
        assertEq(auction.maxDiscountBps(), 1_000);
        assertEq(auction.minBidShares(), MIN_BID);
        assertEq(auction.usd3(), address(usd3));
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        USD3RedemptionAuction(address(auction)).initialize(admin, settler, sink, 25, 1_000, MIN_BID);

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(admin, settler, sink, 25, 1_000, MIN_BID);
    }

    function test_stateLivesInErc7201Namespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(
            address(uint160(uint256(vm.load(address(auction), slot)))), admin, "owner is the namespace's first word"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                  BIDS
    //////////////////////////////////////////////////////////////*/

    function test_placeReplaceAndCancelBid() public {
        vm.startPrank(alice);
        auction.placeBid(1_000_000e6, 100);
        assertEq(auction.bidOf(alice).shares, 1_000_000e6);
        assertEq(auction.bidderCount(), 1);

        auction.placeBid(2_000_000e6, 150);
        assertEq(auction.bidOf(alice).shares, 2_000_000e6, "replaces, not adds");
        assertEq(auction.bidOf(alice).discountBps, 150);
        assertEq(auction.bidderCount(), 1);

        auction.cancelBid();
        assertEq(auction.bidOf(alice).shares, 0);
        assertEq(auction.bidderCount(), 0);

        vm.expectRevert(IUSD3RedemptionAuction.NoBid.selector);
        auction.cancelBid();
        vm.stopPrank();
    }

    function test_placeBidValidatesSizeAndDiscount() public {
        vm.startPrank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.BidTooSmall.selector);
        auction.placeBid(MIN_BID - 1, 100);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeBid(MIN_BID, 110); // not a multiple of the 25 bps tick
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeBid(MIN_BID, 1_025); // above the 10% max
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                               ALLOCATION
    //////////////////////////////////////////////////////////////*/

    function test_fillsDeepestFirstAndSplitsMarginalLevelProRata() public {
        _bid(alice, 2_000_000e6, 200);
        _bid(bob, 3_000_000e6, 150);
        _bid(charlie, 2_000_000e6, 150);
        _bid(dave, 4_000_000e6, 75);

        uint256 cap = 5_000_000e6;
        uint256 aliceQuote = auction.quote(2_000_000e6, 200);
        (uint256 spent, uint256 bought) = _settle(cap);

        assertLe(spent, cap, "spent within cap");
        assertApproxEqAbs(spent, cap, 10, "marginal level absorbs the rest of the cap");
        assertEq(underlyingAsset.balanceOf(alice), aliceQuote, "alice filled in full at her discount");
        assertEq(auction.bidOf(alice).shares, 0, "filled bid removed");

        uint256 bobPaid = underlyingAsset.balanceOf(bob);
        uint256 charliePaid = underlyingAsset.balanceOf(charlie);
        assertApproxEqRel(bobPaid * 2, charliePaid * 3, 1e12, "marginal level splits 60/40 by size");
        assertApproxEqAbs(bobPaid + charliePaid, cap - aliceQuote, 10, "marginal level spends the remainder");

        assertEq(underlyingAsset.balanceOf(dave), 0, "shallower level unfilled");
        assertEq(auction.bidOf(dave).shares, 4_000_000e6, "unfilled bid stays on the book");
        assertEq(usd3.balanceOf(sink), bought, "bought USD3 delivered to sink");
        assertEq(auction.round(), 1);
    }

    function test_partlyFilledBidKeepsRemainderForNextRound() public {
        _bid(alice, 2_000_000e6, 100);
        (, uint256 bought) = _settle(auction.quote(1_000_000e6, 100));
        assertApproxEqAbs(bought, 1_000_000e6, 1);
        assertApproxEqAbs(auction.bidOf(alice).shares, 1_000_000e6, 1, "remainder stays bid");

        (, bought) = _settle(10_000_000e6);
        assertApproxEqAbs(bought, 1_000_000e6, 1, "next round fills the remainder");
        assertEq(auction.bidderCount(), 0);
    }

    function test_everyLevelFillsWhenCapCoversBook() public {
        _bid(alice, 1_000_000e6, 100);
        _bid(bob, 1_000_000e6, 0);

        uint256 expected = auction.quote(1_000_000e6, 100) + auction.quote(1_000_000e6, 0);
        (uint256 spent, uint256 bought) = _settle(10_000_000e6);

        assertEq(spent, expected, "only the cost of the book is pulled");
        assertEq(bought, 2_000_000e6);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC after settlement");
    }

    function test_unfundedBidIsRemovedAndCashFlowsToNextLevel() public {
        _bid(alice, 1_000_000e6, 300);
        _bid(bob, 1_000_000e6, 100);
        vm.prank(alice);
        usd3.approve(address(auction), 0);

        vm.expectEmit(true, true, false, false, address(auction));
        emit IUSD3RedemptionAuction.BidRemoved(1, alice);
        _settle(auction.quote(1_000_000e6, 100));

        assertEq(auction.bidOf(alice).shares, 0, "unfunded bid removed");
        assertEq(underlyingAsset.balanceOf(alice), 0);
        assertEq(underlyingAsset.balanceOf(bob), auction.quote(1_000_000e6, 100), "next level backfills");
    }

    function test_bidIsCappedAtBalanceAndAllowance() public {
        _bid(alice, 2_000_000e6, 100);
        vm.startPrank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES - 1_500_000e6);
        usd3.approve(address(auction), 1_200_000e6);
        vm.stopPrank();

        (, uint256 bought) = _settle(10_000_000e6);

        assertEq(bought, 1_200_000e6, "fill limited to allowance");
        assertEq(auction.bidOf(alice).shares, 800_000e6, "undelivered part stays bid");
    }

    /*//////////////////////////////////////////////////////////////
                             BOOK CHECKS
    //////////////////////////////////////////////////////////////*/

    function test_settleRequiresCompleteSortedBook() public {
        _bid(alice, 1_000_000e6, 100);
        _bid(bob, 1_000_000e6, 200);
        vm.startPrank(settler);

        address[] memory list = new address[](1);
        list[0] = bob;
        vm.expectRevert(IUSD3RedemptionAuction.IncompleteBook.selector);
        auction.settle(list, 1e12);

        list = new address[](2);
        (list[0], list[1]) = (alice, bob);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.NotSorted.selector, 1));
        auction.settle(list, 1e12);

        (list[0], list[1]) = (bob, bob);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.DuplicateBidder.selector, 1));
        auction.settle(list, 1e12);

        (list[0], list[1]) = (bob, charlie);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.NotBidder.selector, 1));
        auction.settle(list, 1e12);
        vm.stopPrank();
    }

    function test_sameDiscountOrderedByAddressSoDuplicatesAreImpossible() public {
        _bid(alice, 1_000_000e6, 100);
        _bid(bob, 1_000_000e6, 100);
        (address lo, address hi) = alice < bob ? (alice, bob) : (bob, alice);

        address[] memory list = new address[](2);
        (list[0], list[1]) = (hi, lo);
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.DuplicateBidder.selector, 1));
        auction.settle(list, 1e12);

        (list[0], list[1]) = (lo, lo);
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.DuplicateBidder.selector, 1));
        auction.settle(list, 1e12);

        (list[0], list[1]) = (lo, hi);
        vm.prank(settler);
        auction.settle(list, 1e12);
    }

    /*//////////////////////////////////////////////////////////////
                                PAYOUTS
    //////////////////////////////////////////////////////////////*/

    function test_failedUsdcPayoutIsOwedAndWithdrawable() public {
        _bid(alice, 1_000_000e6, 100);
        uint256 owed = auction.quote(1_000_000e6, 100);
        vm.mockCallRevert(address(underlyingAsset), abi.encodeCall(IERC20.transfer, (alice, owed)), "blacklisted");

        _settle(10_000_000e6);
        assertEq(auction.owedUsdc(alice), owed);
        assertEq(usd3.balanceOf(sink), 1_000_000e6, "USD3 still delivered");

        vm.clearMockedCalls();
        address recovery = makeAddr("recovery");
        vm.prank(alice);
        auction.withdrawOwed(recovery);
        assertEq(underlyingAsset.balanceOf(recovery), owed);
        assertEq(auction.owedUsdc(alice), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_revertsWhileLossIsPending() public {
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(uint256(0)));
        vm.prank(settler);
        vm.expectRevert(IUSD3RedemptionAuction.PendingLoss.selector);
        auction.settle(new address[](0), 0);
    }

    function test_accessControl() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotSettler.selector);
        auction.settle(new address[](0), 0);

        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSink(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSettler(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.transferOwnership(alice);

        address newSettler = makeAddr("newSettler");
        vm.prank(admin);
        auction.setSettler(newSettler);
        vm.prank(newSettler);
        auction.settle(new address[](0), 0);

        vm.prank(admin);
        auction.transferOwnership(bob);
        assertEq(auction.owner(), bob);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_spendNeverExceedsCap(uint256 cap, uint16 d0, uint16 d1, uint16 d2, uint96 s0, uint96 s1) public {
        cap = bound(cap, 0, 20_000_000e6);
        _bid(alice, bound(s0, MIN_BID, SHARES), uint16(bound(d0, 0, 40)) * 25);
        _bid(bob, bound(s1, MIN_BID, SHARES), uint16(bound(d1, 0, 40)) * 25);
        _bid(charlie, SHARES, uint16(bound(d2, 0, 40)) * 25);

        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        (uint256 spent, uint256 bought) = _settle(cap);

        assertLe(spent, cap);
        assertEq(settlerBefore - underlyingAsset.balanceOf(settler), spent);
        assertEq(usd3.balanceOf(sink), bought);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fundHolder(address holder) internal {
        deal(address(underlyingAsset), holder, SHARES);
        vm.startPrank(holder);
        underlyingAsset.approve(address(strategy), SHARES);
        strategy.deposit(SHARES, holder);
        usd3.approve(address(auction), type(uint256).max);
        vm.stopPrank();
    }

    function _bid(address holder, uint256 shares, uint16 discountBps) internal {
        vm.prank(holder);
        auction.placeBid(shares, discountBps);
    }

    /// @dev The book in settlement order: discount descending, then address ascending.
    function _sortedBook() internal view returns (address[] memory list) {
        list = auction.bidders();
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                if (_before(list[j], list[i])) (list[i], list[j]) = (list[j], list[i]);
            }
        }
    }

    function _before(address a, address b) internal view returns (bool) {
        uint16 da = auction.bidOf(a).discountBps;
        uint16 db = auction.bidOf(b).discountBps;
        return da > db || (da == db && a < b);
    }

    function _settle(uint256 cap) internal returns (uint256 spent, uint256 bought) {
        address[] memory list = _sortedBook();
        vm.prank(settler);
        (spent, bought) = auction.settle(list, cap);
    }
}
