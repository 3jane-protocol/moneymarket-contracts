// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {MockRedemptionSource} from "./mocks/MockRedemptionSource.sol";
import {MockSmartWallet} from "./mocks/MockSmartWallet.sol";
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
        assertEq(auction.refundRecipient(), refundRecipient);
        assertEq(auction.maxDiscountBps(), MAX_DISCOUNT);
        assertEq(auction.claimPeriod(), CLAIM_PERIOD);
        assertEq(auction.usd3(), address(usd3));
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        USD3RedemptionAuction(address(auction))
            .initialize(admin, settler, origination, refundRecipient, MAX_DISCOUNT, CLAIM_PERIOD);

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(admin, settler, origination, refundRecipient, MAX_DISCOUNT, CLAIM_PERIOD);
    }

    function test_stateLivesInErc7201Namespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(
            address(uint160(uint256(vm.load(address(auction), slot)))), admin, "owner is the namespace's first word"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                 CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_claimRedeemsAndReturnsSpread() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _allocate(bob, bobKey, 500_000e6, 100, address(0));
        uint256 funding = _fundingForBook();
        _open(funding);

        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 debtSharesBefore = _originationBorrowShares();

        vm.prank(alice);
        usd3.approve(address(auction), 1_000_000e6);
        assertEq(_claim(a, 1_000_000e6, ""), payout);

        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "shares burned");
        assertEq(underlyingAsset.balanceOf(alice), payout, "seller paid NAV less discount");
        assertLt(_originationBorrowShares(), debtSharesBefore, "repayment applied to the origination debt");
        assertEq(auction.getRound(round).funding, funding - repayment, "round funding drawn by the NAV redeemed");
        assertEq(underlyingAsset.balanceOf(address(auction)), auction.reserved(), "only reserved cash remains");
        assertApproxEqAbs(strategy.nav() - strategy.totalAssets(), repayment - payout, 2, "spread returned to USD3");
        assertEq(auction.claimed(alice, bids[a]), 1_000_000e6);
    }

    function test_claimWithPermitInOneTransaction() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        _claim(a, 1_000_000e6, _signPermit(aliceKey, alice, 1_000_000e6));
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6);
    }

    function test_permitSubmittedByAnyoneFirstStillClaims() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        bytes memory auth = _signPermit(aliceKey, alice, 1_000_000e6);
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(auth, (uint256, uint8, bytes32, bytes32));
        IERC20Permit(address(usd3)).permit(alice, address(auction), 1_000_000e6, deadline, v, r, s);

        _claim(a, 1_000_000e6, auth);
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6);
    }

    function test_allocationClaimsInPartsUpToItsSize() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        _claim(a, 400_000e6, "");
        vm.warp(block.timestamp + 12 hours);
        _claim(a, 600_000e6, "");
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6);

        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidClaim.selector);
        auction.claim(_c(a), 1, "");
    }

    function test_rejectsClaimsOutsideTheBook() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _allocate(bob, bobKey, 500_000e6, 100, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        // Bob cannot claim Alice's allocation: the signature is checked against the caller.
        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.BadSignature.selector);
        auction.claim(_c(a), 1e6, "");

        // Alice cannot improve her terms: they are part of what she signed.
        IUSD3RedemptionAuction.Claim memory better = _c(a);
        better.bid.discountBps = 0;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.BadSignature.selector);
        auction.claim(better, 1e6, "");

        // Nor claim more than 3Jane allocated: the allocation is part of the leaf.
        IUSD3RedemptionAuction.Claim memory more = _c(a);
        more.allocated = 2_000_000e6;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(more, 1e6, "");

        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidClaim.selector);
        auction.claim(_c(a), 0, "");
    }

    function test_rootCannotChangeSignedTerms() public {
        // Alice signs 1M at 2%; 3Jane's root lists her at 5%.
        IUSD3RedemptionAuction.Bid memory signed =
            IUSD3RedemptionAuction.Bid({shares: 1_000_000e6, discountBps: 200, round: round, source: address(0)});
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(aliceKey, auction.hashBid(alice, signed));
        IUSD3RedemptionAuction.Bid memory posted =
            IUSD3RedemptionAuction.Bid({shares: 1_000_000e6, discountBps: 500, round: round, source: address(0)});
        uint256 a = _addLeaf(alice, posted, abi.encodePacked(r, s_, v), 1_000_000e6);
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        // The posted terms carry no valid signature...
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.BadSignature.selector);
        auction.claim(_c(a), 1_000_000e6, "");

        // ...and the signed terms are not in the root.
        IUSD3RedemptionAuction.Claim memory c = _c(a);
        c.bid = signed;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(c, 1_000_000e6, "");
    }

    function test_allocationAboveSignedSizeIsRejected() public {
        uint256 a = _allocatePart(alice, aliceKey, 1_000_000e6, 1_500_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        IUSD3RedemptionAuction.Claim memory c = _c(a);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidClaim.selector);
        auction.claim(c, 1e6, "");
    }

    function test_twoLeavesForOneBidNeverRedeemMoreThanSigned() public {
        uint256 a = _allocatePart(alice, aliceKey, 1_000_000e6, 800_000e6, 200, address(0));
        uint256 dup = _addLeaf(alice, bids[a], sigs[a], 700_000e6);
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        _claim(a, 800_000e6, "");
        // The second leaf allows 700k, but claims are totalled per signed bid.
        IUSD3RedemptionAuction.Claim memory c = _c(dup);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidClaim.selector);
        auction.claim(c, 1e6, "");
        assertEq(auction.claimed(alice, bids[a]), 800_000e6);
    }

    function test_contractWalletClaimsWithErc1271Signature() public {
        (address signer, uint256 signerKey) = makeAddrAndKey("safeSigner");
        MockSmartWallet wallet = new MockSmartWallet(signer);
        vm.prank(alice);
        usd3.transfer(address(wallet), 1_000_000e6);

        // The wallet's signer signs the bid; the wallet validates it under ERC-1271.
        IUSD3RedemptionAuction.Bid memory bid =
            IUSD3RedemptionAuction.Bid({shares: 1_000_000e6, discountBps: 200, round: round, source: address(0)});
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(signerKey, auction.hashBid(address(wallet), bid));
        uint256 w = _addLeaf(address(wallet), bid, abi.encodePacked(r, s_, v), 1_000_000e6);
        _open(_fundingForBook());

        IUSD3RedemptionAuction.Claim memory c = _c(w);
        vm.startPrank(signer);
        wallet.execute(address(usd3), abi.encodeCall(IERC20.approve, (address(auction), 1_000_000e6)));
        wallet.execute(address(auction), abi.encodeCall(IUSD3RedemptionAuction.claim, (c, 1_000_000e6, "")));
        vm.stopPrank();

        assertEq(usd3.balanceOf(address(wallet)), 0);
        assertEq(underlyingAsset.balanceOf(address(wallet)), auction.quote(1_000_000e6, 200), "wallet paid");
    }

    function test_claimPeriodAndClose() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 funding = _fundingForBook();
        _open(funding);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodActive.selector);
        auction.closeRound(round);

        vm.warp(block.timestamp + CLAIM_PERIOD + 1);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        auction.claim(_c(a), 1e6, "");

        auction.closeRound(round);
        assertEq(underlyingAsset.balanceOf(refundRecipient), funding, "unused funding to the refund recipient");
        assertEq(underlyingAsset.balanceOf(settler), settlerBefore, "not to the settler");
        assertEq(auction.reserved(), 0);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0);
    }

    function test_unopenedRoundRejectsClaims() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        auction.claim(_c(a), 1e6, "");
    }

    function test_movedFundsOnlyFailTheirOwnClaim() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES);

        vm.prank(alice);
        vm.expectRevert();
        auction.claim(_c(a), 1_000_000e6, "");

        _claim(b, 1_000_000e6, _signPermit(bobKey, bob, 1_000_000e6));
        assertEq(usd3.balanceOf(bob), SHARES - 1_000_000e6, "others unaffected");
    }

    function test_spreadRaisesPriceForHoldersWhoStay() public {
        uint256 a = _allocate(alice, aliceKey, 2_000_000e6, 500, address(0));
        _open(_fundingForBook());
        uint256 ppsBefore = strategy.convertToAssets(1e6);
        _claim(a, 2_000_000e6, _signPermit(aliceKey, alice, 2_000_000e6));
        vm.prank(management);
        strategy.setProfitMaxUnlockTime(0);
        vm.prank(keeper);
        strategy.report();
        assertGt(strategy.convertToAssets(1e6), ppsBefore, "redeeming below NAV is accretive");
    }

    /*//////////////////////////////////////////////////////////////
                               OPEN ROUND
    //////////////////////////////////////////////////////////////*/

    function test_openRoundChecks() public {
        _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        bytes32 root = _root();
        vm.startPrank(settler);

        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunding.selector);
        auction.openRound(round, root, 1);

        underlyingAsset.transfer(address(auction), 2e6);
        vm.expectRevert(IUSD3RedemptionAuction.RoundNotOver.selector);
        auction.openRound(uint64(block.timestamp + 1), root, 1e6);

        vm.expectRevert(IUSD3RedemptionAuction.InvalidConfig.selector);
        auction.openRound(round, bytes32(0), 1e6);

        auction.openRound(round, root, 1e6);
        vm.expectRevert(IUSD3RedemptionAuction.RoundAlreadyOpened.selector);
        auction.openRound(round, root, 1e6);

        // Funding already reserved for an open round cannot back another.
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunding.selector);
        auction.openRound(round - 1, root, 2e6);
        vm.stopPrank();

        assertEq(auction.getRound(round).deadline, block.timestamp + CLAIM_PERIOD);
    }

    function test_claimBeyondRoundFundingReverts() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(strategy.previewRedeem(500_000e6));
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);
        _claim(a, 500_000e6, "");

        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunding.selector);
        auction.claim(_c(a), 1e6, "");
    }

    /*//////////////////////////////////////////////////////////////
                           REDEMPTION SOURCES
    //////////////////////////////////////////////////////////////*/

    function _listedSource() internal returns (MockRedemptionSource source) {
        source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        vm.prank(admin);
        auction.setSource(address(source), true);
        vm.prank(alice);
        usd3.transfer(address(source), 1_000_000e6);
    }

    function test_sourceDeliversAndOwnerIsPaidThroughIt() public {
        MockRedemptionSource source = _listedSource();
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        uint256 funding = _fundingForBook();
        _open(funding);
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repayment = strategy.previewRedeem(1_000_000e6);

        _claim(b, 1_000_000e6, hex"c0ffee");

        assertEq(underlyingAsset.balanceOf(bob), payout, "payout reached the owner via the source");
        assertEq(auction.getRound(round).funding, funding - repayment, "fronted payout came back");
        assertEq(source.lastAuth(), hex"c0ffee", "auth passed through");
        assertEq(underlyingAsset.allowance(address(auction), address(source)), 0, "approval revoked");
    }

    function test_shortDeliveryReverts() public {
        MockRedemptionSource source = _listedSource();
        source.setShort(true);
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        _open(_fundingForBook());

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.ShortDelivery.selector, address(source)));
        auction.claim(_c(b), 1_000_000e6, "");
    }

    function test_unlistedSourceIsRejected() public {
        MockRedemptionSource source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        _open(_fundingForBook());

        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.UnknownSource.selector);
        auction.claim(_c(b), 1_000_000e6, "");
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_revertsWhileLossIsPending() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(uint256(0)));
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.PendingLoss.selector);
        auction.claim(_c(a), 1e6, "");
    }

    function test_rejectsDiscountAboveMax() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, MAX_DISCOUNT + 1, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.claim(_c(a), 1e6, "");
    }

    function test_accessControl() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotSettler.selector);
        auction.openRound(round, bytes32(uint256(1)), 0);

        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setBorrower(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSettler(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(alice, true);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setClaimPeriod(1 days);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setRefundRecipient(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.transferOwnership(alice);

        vm.startPrank(admin);
        auction.setBorrower(bob);
        auction.setSource(bob, true);
        auction.setClaimPeriod(3 days);
        auction.setRefundRecipient(alice);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setRefundRecipient(address(0));
        auction.transferOwnership(bob);
        vm.stopPrank();
        assertEq(auction.borrower(), bob);
        assertTrue(auction.isSource(bob));
        assertEq(auction.claimPeriod(), 3 days);
        assertEq(auction.refundRecipient(), alice);
        assertEq(auction.owner(), bob);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_cashConservation(uint96 s0, uint96 s1, uint16 d0, uint16 d1) public {
        uint256 shares0 = bound(s0, 1e6, 2_000_000e6);
        uint256 shares1 = bound(s1, 1e6, 2_000_000e6);
        uint256 a = _allocate(alice, aliceKey, shares0, uint16(bound(d0, 0, MAX_DISCOUNT)), address(0));
        uint256 b = _allocate(bob, bobKey, shares1, uint16(bound(d1, 0, MAX_DISCOUNT)), address(0));
        uint256 funding = _fundingForBook();
        _open(funding);
        uint256 supplyBefore = usd3.totalSupply();

        uint256 paid = _claim(a, shares0, _signPermit(aliceKey, alice, shares0));
        paid += _claim(b, shares1, _signPermit(bobKey, bob, shares1));

        uint256 used = funding - auction.getRound(round).funding;
        assertLe(paid, used, "sellers never receive more than NAV");
        assertEq(usd3.totalSupply(), supplyBefore - shares0 - shares1);
        assertEq(underlyingAsset.balanceOf(address(auction)), auction.reserved(), "auction holds only reserved cash");
        assertEq(underlyingAsset.balanceOf(alice) + underlyingAsset.balanceOf(bob), paid);
    }
}
