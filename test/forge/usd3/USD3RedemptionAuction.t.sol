// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {MockRedemptionSource} from "./mocks/MockRedemptionSource.sol";
import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Initializable} from "../../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";

contract USD3RedemptionAuctionTest is RedemptionAuctionFixture {
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal charlie = makeAddr("charlie");
    address internal dave = makeAddr("dave");

    function setUp() public override {
        super.setUp();
        _fundHolder(alice, SHARES);
        _fundHolder(bob, SHARES);
        _fundHolder(charlie, SHARES);
        _fundHolder(dave, SHARES);
        _openOriginationDebt();
    }

    /*//////////////////////////////////////////////////////////////
                           PROXY AND STORAGE
    //////////////////////////////////////////////////////////////*/

    function test_initializesBehindProxy() public view {
        assertEq(auction.owner(), admin);
        assertEq(auction.settler(), settler);
        assertEq(auction.borrower(), origination);
        assertEq(auction.tickBps(), 25);
        assertEq(auction.maxDiscountBps(), 1_000);
        assertEq(auction.minBidShares(), MIN_BID);
        assertEq(auction.usd3(), address(usd3));
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        USD3RedemptionAuction(address(auction)).initialize(admin, settler, origination, 25, 1_000, MIN_BID);

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(admin, settler, origination, 25, 1_000, MIN_BID);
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
        auction.placeBid(1_000_000e6, 100, address(0));
        assertEq(auction.bidOf(alice).shares, 1_000_000e6);
        assertEq(auction.bidderCount(), 1);

        auction.placeBid(2_000_000e6, 150, address(0));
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
        auction.placeBid(MIN_BID - 1, 100, address(0));
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeBid(MIN_BID, 110, address(0)); // not a multiple of the 25 bps tick
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeBid(MIN_BID, 1_025, address(0)); // above the 10% max
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                          REDEMPTION ACCOUNTING
    //////////////////////////////////////////////////////////////*/

    function test_settlementRepaysDebtBurnsSharesAndReturnsSpread() public {
        _bid(alice, 1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        uint256 debtSharesBefore = _originationBorrowShares();

        (uint256 burned, uint256 paid) = _settle(10_000_000e6);

        assertEq(burned, 1_000_000e6);
        assertEq(paid, payout);
        assertEq(usd3.totalSupply(), supplyBefore - burned, "shares burned");
        assertEq(underlyingAsset.balanceOf(alice), payout, "seller paid NAV less discount");
        assertEq(
            settlerBefore - underlyingAsset.balanceOf(settler), repayment, "settler funds exactly the NAV redeemed"
        );
        assertLt(_originationBorrowShares(), debtSharesBefore, "repayment applied to the origination debt");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction keeps nothing");
        // The discount sits in USD3 as unreported profit: live NAV exceeds recorded assets by the spread.
        assertApproxEqAbs(strategy.nav() - strategy.totalAssets(), repayment - payout, 2, "spread returned to USD3");
    }

    function test_spreadRaisesPriceForHoldersWhoStay() public {
        _bid(alice, 2_000_000e6, 500);
        uint256 ppsBefore = strategy.convertToAssets(1e6);

        _settle(10_000_000e6);
        vm.prank(management);
        strategy.setProfitMaxUnlockTime(0);
        vm.prank(keeper);
        strategy.report();

        assertGt(strategy.convertToAssets(1e6), ppsBefore, "redeeming below NAV is accretive");
    }

    /*//////////////////////////////////////////////////////////////
                               ALLOCATION
    //////////////////////////////////////////////////////////////*/

    function test_fillsDeepestFirstAndSplitsMarginalLevelProRata() public {
        _bid(alice, 2_000_000e6, 200);
        _bid(bob, 3_000_000e6, 150);
        _bid(charlie, 2_000_000e6, 150);
        _bid(dave, 4_000_000e6, 75);

        // Cap is repayment cash, i.e. the NAV redeemed: alice's 2M fits, then 3M NAV is split across bob and charlie.
        uint256 cap = strategy.convertToAssets(5_000_000e6);
        uint256 aliceQuote = auction.quote(2_000_000e6, 200);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        (uint256 burned,) = _settle(cap);

        assertApproxEqAbs(settlerBefore - underlyingAsset.balanceOf(settler), cap, 4, "repayment within cap");
        assertApproxEqAbs(burned, 5_000_000e6, 4);
        assertEq(underlyingAsset.balanceOf(alice), aliceQuote, "alice filled in full at her discount");
        assertEq(auction.bidOf(alice).shares, 0, "filled bid removed");

        uint256 bobSold = 3_000_000e6 - auction.bidOf(bob).shares;
        uint256 charlieSold = 2_000_000e6 - auction.bidOf(charlie).shares;
        assertApproxEqRel(bobSold * 2, charlieSold * 3, 1e12, "marginal level splits 60/40 by size");

        assertEq(underlyingAsset.balanceOf(dave), 0, "shallower level unfilled");
        assertEq(auction.bidOf(dave).shares, 4_000_000e6, "unfilled bid stays on the book");
        assertEq(auction.round(), 1);
    }

    function test_partlyFilledBidKeepsRemainderForNextRound() public {
        _bid(alice, 2_000_000e6, 100);
        (uint256 burned,) = _settle(strategy.convertToAssets(1_000_000e6));
        assertApproxEqAbs(burned, 1_000_000e6, 1);
        assertApproxEqAbs(auction.bidOf(alice).shares, 1_000_000e6, 1, "remainder stays bid");

        (burned,) = _settle(10_000_000e6);
        assertApproxEqAbs(burned, 1_000_000e6, 1, "next round fills the remainder");
        assertEq(auction.bidderCount(), 0);
    }

    function test_unfundedBidIsRemovedAndCashFlowsToNextLevel() public {
        _bid(alice, 1_000_000e6, 300);
        _bid(bob, 1_000_000e6, 100);
        vm.prank(alice);
        usd3.approve(address(auction), 0);

        vm.expectEmit(true, true, false, false, address(auction));
        emit IUSD3RedemptionAuction.BidRemoved(1, alice);
        _settle(strategy.convertToAssets(1_000_000e6));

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

        (uint256 burned,) = _settle(10_000_000e6);

        assertEq(burned, 1_200_000e6, "fill limited to allowance");
        assertEq(auction.bidOf(alice).shares, 800_000e6, "undelivered part stays bid");
    }

    function test_emptyRoundMovesNoCash() public {
        _bid(alice, 1_000_000e6, 100);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        (uint256 burned, uint256 paid) = _settle(0);
        assertEq(burned + paid, 0);
        assertEq(underlyingAsset.balanceOf(settler), settlerBefore);
        assertEq(auction.round(), 1);
    }

    /*//////////////////////////////////////////////////////////////
                           REDEMPTION SOURCES
    //////////////////////////////////////////////////////////////*/

    function _listedSource() internal returns (MockRedemptionSource source) {
        source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)), 500);
        vm.prank(alice);
        usd3.transfer(address(source), 1_000_000e6);
        vm.prank(admin);
        auction.setSource(address(source), true);
    }

    function test_sourceDeliversAndSellerIsPaidThroughIt() public {
        MockRedemptionSource source = _listedSource();
        vm.prank(charlie);
        auction.placeBid(1_000_000e6, 200, address(source));
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 charlieBefore = underlyingAsset.balanceOf(charlie);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        (uint256 burned,) = _settle(10_000_000e6);

        assertEq(source.prepareCalls(), 1, "sources are prepared once per settlement");
        assertEq(burned, 1_000_000e6);
        assertEq(usd3.totalSupply(), supplyBefore - burned, "delivered shares redeemed");
        assertEq(underlyingAsset.balanceOf(charlie) - charlieBefore, payout, "payout reached the seller via the source");
        assertEq(settlerBefore - underlyingAsset.balanceOf(settler), repayment, "fronted payout refunded");
        assertEq(underlyingAsset.allowance(address(auction), address(source)), 0, "approval revoked");
    }

    function test_shortDeliveryRevertsSettlement() public {
        MockRedemptionSource source = _listedSource();
        source.setMode(MockRedemptionSource.Mode.Short);
        vm.prank(charlie);
        auction.placeBid(1_000_000e6, 200, address(source));

        address[] memory list = _sortedBook();
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.ShortDelivery.selector, address(source)));
        auction.settle(list, 10_000_000e6);
    }

    function test_sourceCannotReenterDuringSettlement() public {
        MockRedemptionSource source = _listedSource();
        source.setMode(MockRedemptionSource.Mode.Reenter);
        vm.prank(charlie);
        auction.placeBid(1_000_000e6, 200, address(source));

        address[] memory list = _sortedBook();
        vm.prank(settler);
        vm.expectRevert(IUSD3RedemptionAuction.Reentrancy.selector);
        auction.settle(list, 10_000_000e6);
    }

    function test_delistedSourceBidIsRemoved() public {
        MockRedemptionSource source = _listedSource();
        vm.prank(charlie);
        auction.placeBid(1_000_000e6, 200, address(source));
        vm.prank(admin);
        auction.setSource(address(source), false);

        vm.expectEmit(true, true, false, false, address(auction));
        emit IUSD3RedemptionAuction.BidRemoved(1, charlie);
        (uint256 burned,) = _settle(10_000_000e6);
        assertEq(burned, 0);
    }

    function test_placeBidChecksSourceListingAndItsDiscountCap() public {
        MockRedemptionSource source = _listedSource();
        vm.startPrank(charlie);
        vm.expectRevert(IUSD3RedemptionAuction.UnknownSource.selector);
        auction.placeBid(1_000_000e6, 200, makeAddr("notListed"));
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeBid(1_000_000e6, 525, address(source)); // above the source's 5% cap
        vm.stopPrank();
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

        uint256 supplyBefore = usd3.totalSupply();
        _settle(10_000_000e6);
        assertEq(auction.owedUsdc(alice), owed);
        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "shares still burned");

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
        auction.setBorrower(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(alice, true);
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
        auction.setBorrower(bob);
        assertEq(auction.borrower(), bob);

        vm.prank(admin);
        auction.transferOwnership(bob);
        assertEq(auction.owner(), bob);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_cashConservation(uint256 cap, uint16 d0, uint16 d1, uint16 d2, uint96 s0, uint96 s1) public {
        cap = bound(cap, 0, 6_000_000e6);
        _bid(alice, bound(s0, MIN_BID, SHARES), uint16(bound(d0, 0, 40)) * 25);
        _bid(bob, bound(s1, MIN_BID, SHARES), uint16(bound(d1, 0, 40)) * 25);
        _bid(charlie, SHARES, uint16(bound(d2, 0, 40)) * 25);

        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        uint256 supplyBefore = usd3.totalSupply();
        (uint256 burned, uint256 paid) = _settle(cap);
        uint256 repaid = settlerBefore - underlyingAsset.balanceOf(settler);

        assertLe(repaid, cap + 3, "repayment within cap plus one unit per fill");
        assertLe(paid, repaid, "sellers never receive more than NAV");
        assertEq(usd3.totalSupply(), supplyBefore - burned);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0);
        assertEq(
            underlyingAsset.balanceOf(alice) + underlyingAsset.balanceOf(bob) + underlyingAsset.balanceOf(charlie), paid
        );
    }
}
