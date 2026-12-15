// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {MockRedemptionSource} from "./mocks/MockRedemptionSource.sol";
import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "../../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {Initializable} from "../../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";

contract USD3RedemptionAuctionTest is RedemptionAuctionFixture {
    address internal alice;
    uint256 internal aliceKey;
    address internal bob;
    uint256 internal bobKey;

    function setUp() public override {
        super.setUp();
        (alice, aliceKey) = makeAddrAndKey("alice");
        (bob, bobKey) = makeAddrAndKey("bob");
        _fundHolder(alice, SHARES);
        _fundHolder(bob, SHARES);
        _fundHolder(makeAddr("vaultHolderA"), SHARES);
        _fundHolder(makeAddr("vaultHolderB"), SHARES);
        _openOriginationDebt();
    }

    /*//////////////////////////////////////////////////////////////
                           PROXY AND STORAGE
    //////////////////////////////////////////////////////////////*/

    function test_initializesBehindProxy() public view {
        assertEq(auction.owner(), admin);
        assertEq(auction.settler(), settler);
        assertEq(auction.borrower(), origination);
        assertEq(auction.maxDiscountBps(), MAX_DISCOUNT);
        assertEq(auction.usd3(), address(usd3));
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        USD3RedemptionAuction(address(auction)).initialize(admin, settler, origination, MAX_DISCOUNT);

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(admin, settler, origination, MAX_DISCOUNT);
    }

    function test_stateLivesInErc7201Namespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(
            address(uint160(uint256(vm.load(address(auction), slot)))), admin, "owner is the namespace's first word"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                 SWEEP
    //////////////////////////////////////////////////////////////*/

    function test_sweepRedeemsUnderPermitAndReturnsSpread() public {
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        uint256 debtSharesBefore = _originationBorrowShares();
        assertEq(usd3.allowance(alice, address(auction)), 0, "nothing approved on-chain before the sweep");

        (uint256 burned, uint256 paid) = _sweep(_one(_walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6)));

        assertEq(burned, 1_000_000e6);
        assertEq(paid, payout);
        assertEq(usd3.totalSupply(), supplyBefore - burned, "shares burned");
        assertEq(underlyingAsset.balanceOf(alice), payout, "seller paid NAV less discount");
        assertEq(
            settlerBefore - underlyingAsset.balanceOf(settler), repayment, "settler funds exactly the NAV redeemed"
        );
        assertLt(_originationBorrowShares(), debtSharesBefore, "repayment applied to the origination debt");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction keeps nothing");
        assertApproxEqAbs(strategy.nav() - strategy.totalAssets(), repayment - payout, 2, "spread returned to USD3");
        assertEq(auction.filledShares(alice, 1), 1_000_000e6, "fill recorded against the bid");
    }

    function test_bidFillsAcrossSweepsUpToItsSignedSize() public {
        // First sweep submits the permit and fills 400k; later sweeps use the allowance left over.
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 400_000e6);
        _sweep(_one(f));
        assertEq(auction.filledShares(alice, 1), 400_000e6);

        vm.roll(block.number + 5);
        f.shares = 600_000e6;
        _sweep(_one(f));
        assertEq(auction.filledShares(alice, 1), 1_000_000e6);
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6, "filled in two sweeps");
        assertEq(underlyingAsset.balanceOf(alice), auction.quote(1_000_000e6, 200), "paid for the whole bid");

        f.shares = 1;
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.InvalidFill.selector, 0));
        auction.sweep(round, bytes32(0), _one(f));
    }

    function test_sameBidTwiceInOneSweepCannotExceedItsSize() public {
        IUSD3RedemptionAuction.Fill[] memory fills = new IUSD3RedemptionAuction.Fill[](2);
        fills[0] = _walletFill(alice, aliceKey, 1_000_000e6, 200, 600_000e6);
        fills[1] = fills[0];
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.InvalidFill.selector, 1));
        auction.sweep(round, bytes32(0), fills);
    }

    function test_multipleSellersAtTheirOwnDiscounts() public {
        IUSD3RedemptionAuction.Fill[] memory fills = new IUSD3RedemptionAuction.Fill[](2);
        fills[0] = _walletFill(alice, aliceKey, 1_000_000e6, 300, 1_000_000e6);
        fills[1] = _walletFill(bob, bobKey, 2_000_000e6, 100, 500_000e6);

        (uint256 burned, uint256 paid) = _sweep(fills);

        assertEq(burned, 1_500_000e6);
        assertEq(underlyingAsset.balanceOf(alice), auction.quote(1_000_000e6, 300));
        assertEq(underlyingAsset.balanceOf(bob), auction.quote(500_000e6, 100));
        assertEq(paid, underlyingAsset.balanceOf(alice) + underlyingAsset.balanceOf(bob));
    }

    function test_existingAllowanceWorksWithoutPermit() public {
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6);
        f.auth = "";
        vm.prank(alice);
        usd3.approve(address(auction), 1_000_000e6);

        (uint256 burned,) = _sweep(_one(f));
        assertEq(burned, 1_000_000e6);
    }

    function test_permitSubmittedByAnyoneFirstStillFills() public {
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6);
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(f.auth, (uint256, uint8, bytes32, bytes32));
        IERC20Permit(address(usd3)).permit(alice, address(auction), 1_000_000e6, deadline, v, r, s);

        (uint256 burned,) = _sweep(_one(f));
        assertEq(burned, 1_000_000e6);
    }

    function test_movedFundsRevertTheSweep() public {
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6);
        vm.prank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES);

        vm.prank(settler);
        vm.expectRevert();
        auction.sweep(round, bytes32(0), _one(f));
    }

    function test_spreadRaisesPriceForHoldersWhoStay() public {
        uint256 ppsBefore = strategy.convertToAssets(1e6);
        _sweep(_one(_walletFill(alice, aliceKey, 2_000_000e6, 500, 2_000_000e6)));
        vm.prank(management);
        strategy.setProfitMaxUnlockTime(0);
        vm.prank(keeper);
        strategy.report();
        assertGt(strategy.convertToAssets(1e6), ppsBefore, "redeeming below NAV is accretive");
    }

    /*//////////////////////////////////////////////////////////////
                              FILL CHECKS
    //////////////////////////////////////////////////////////////*/

    function test_rejectsFillsThatDoNotMatchTheirBid() public {
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6);
        vm.startPrank(settler);

        IUSD3RedemptionAuction.Fill memory bad = f;
        bad.signature = _signBid(bobKey, f.bid);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.BadSignature.selector, 0));
        auction.sweep(round, bytes32(0), _one(bad));

        bad = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_001e6);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.InvalidFill.selector, 0));
        auction.sweep(round, bytes32(0), _one(bad));

        bad = _walletFill(alice, aliceKey, 1_000_000e6, 200, 0);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.InvalidFill.selector, 0));
        auction.sweep(round, bytes32(0), _one(bad));

        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.WrongRound.selector, 0));
        auction.sweep(round - 1, bytes32(0), _one(f));

        vm.expectRevert(IUSD3RedemptionAuction.RoundNotClosed.selector);
        auction.sweep(uint64(block.timestamp + 1), bytes32(0), _one(f));
        vm.stopPrank();

        IUSD3RedemptionAuction.Fill memory deep = _walletFill(alice, aliceKey, 1_000_000e6, MAX_DISCOUNT + 25, 1e6);
        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.InvalidDiscount.selector, 0));
        auction.sweep(round, bytes32(0), _one(deep));
    }

    function test_spentPermitNonceDropsTheBid() public {
        IUSD3RedemptionAuction.Fill memory f = _walletFill(alice, aliceKey, 1_000_000e6, 200, 1_000_000e6);
        // Alice cancels on her own: any other USD3 permit spends the nonce the held permit was signed against.
        bytes memory other = _signPermit(aliceKey, alice, 1);
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(other, (uint256, uint8, bytes32, bytes32));
        IERC20Permit(address(usd3)).permit(alice, address(auction), 1, deadline, v, r, s);

        vm.prank(settler);
        vm.expectRevert();
        auction.sweep(round, bytes32(0), _one(f));
    }

    /*//////////////////////////////////////////////////////////////
                           REDEMPTION SOURCES
    //////////////////////////////////////////////////////////////*/

    function _sourceFill(MockRedemptionSource source) internal returns (IUSD3RedemptionAuction.Fill memory f) {
        vm.prank(alice);
        usd3.transfer(address(source), 1_000_000e6);
        f.bid = _bid(bob, 1_000_000e6, 200, 7, address(source));
        f.signature = _signBid(bobKey, f.bid);
        f.auth = hex"c0ffee";
        f.shares = 1_000_000e6;
    }

    function test_sourceDeliversAndSellerIsPaidThroughIt() public {
        MockRedemptionSource source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        vm.prank(admin);
        auction.setSource(address(source), true);
        IUSD3RedemptionAuction.Fill memory f = _sourceFill(source);
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        _sweep(_one(f));

        assertEq(underlyingAsset.balanceOf(bob), payout, "payout reached the seller via the source");
        assertEq(settlerBefore - underlyingAsset.balanceOf(settler), repayment, "fronted payout refunded");
        assertEq(source.lastAuth(), hex"c0ffee", "auth passed through");
        assertEq(underlyingAsset.allowance(address(auction), address(source)), 0, "approval revoked");
    }

    function test_shortDeliveryReverts() public {
        MockRedemptionSource source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        vm.prank(admin);
        auction.setSource(address(source), true);
        source.setShort(true);
        IUSD3RedemptionAuction.Fill memory f = _sourceFill(source);

        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.ShortDelivery.selector, address(source)));
        auction.sweep(round, bytes32(0), _one(f));
    }

    function test_unlistedSourceIsRejected() public {
        MockRedemptionSource source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        IUSD3RedemptionAuction.Fill memory f = _sourceFill(source);

        vm.prank(settler);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.UnknownSource.selector, 0));
        auction.sweep(round, bytes32(0), _one(f));
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_revertsWhileLossIsPending() public {
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(uint256(0)));
        vm.prank(settler);
        vm.expectRevert(IUSD3RedemptionAuction.PendingLoss.selector);
        auction.sweep(round, bytes32(0), new IUSD3RedemptionAuction.Fill[](0));
    }

    function test_accessControl() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotSettler.selector);
        auction.sweep(round, bytes32(0), new IUSD3RedemptionAuction.Fill[](0));

        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setBorrower(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSettler(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(alice, true);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.transferOwnership(alice);

        vm.startPrank(admin);
        auction.setBorrower(bob);
        auction.setSource(bob, true);
        auction.transferOwnership(bob);
        vm.stopPrank();
        assertEq(auction.borrower(), bob);
        assertTrue(auction.isSource(bob));
        assertEq(auction.owner(), bob);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_cashConservation(uint96 s0, uint96 s1, uint16 d0, uint16 d1) public {
        IUSD3RedemptionAuction.Fill[] memory fills = new IUSD3RedemptionAuction.Fill[](2);
        fills[0] = _walletFill(alice, aliceKey, SHARES, uint16(bound(d0, 0, MAX_DISCOUNT)), bound(s0, 1, 2_000_000e6));
        fills[1] = _walletFill(bob, bobKey, SHARES, uint16(bound(d1, 0, MAX_DISCOUNT)), bound(s1, 1, 2_000_000e6));
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        uint256 supplyBefore = usd3.totalSupply();

        (uint256 burned, uint256 paid) = _sweep(fills);
        uint256 repaid = settlerBefore - underlyingAsset.balanceOf(settler);

        assertLe(paid, repaid, "sellers never receive more than NAV");
        assertEq(usd3.totalSupply(), supplyBefore - burned);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0);
        assertEq(underlyingAsset.balanceOf(alice) + underlyingAsset.balanceOf(bob), paid);
    }
}
