// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {MockRedemptionSource} from "./mocks/MockRedemptionSource.sol";
import {MockSmartWallet} from "./mocks/MockSmartWallet.sol";
import {USD3} from "../../../src/usd3/USD3.sol";
import {IMorphoCredit} from "../../../src/interfaces/IMorpho.sol";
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
        assertEq(auction.claimPeriod(), CLAIM_PERIOD);
        assertEq(auction.usd3(), address(usd3));
        assertEq(auction.usdc(), address(underlyingAsset));
        assertEq(auction.morpho(), address(morpho));
        assertEq(USD3(address(strategy)).redemptionAuction(), address(auction));
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        USD3RedemptionAuction(address(auction)).initialize(admin, settler, origination, MAX_DISCOUNT, CLAIM_PERIOD);

        USD3RedemptionAuction implementation =
            new USD3RedemptionAuction(address(usd3), address(underlyingAsset), address(morpho));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(admin, settler, origination, MAX_DISCOUNT, CLAIM_PERIOD);
    }

    function test_constructorRejectsZeroAddresses() public {
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new USD3RedemptionAuction(address(usd3), address(underlyingAsset), address(0));
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new USD3RedemptionAuction(address(0), address(underlyingAsset), address(morpho));
    }

    function test_stateLivesInErc7201Namespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(
            address(uint160(uint256(vm.load(address(auction), slot)))), admin, "owner is the namespace's first word"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                RESERVE
    //////////////////////////////////////////////////////////////*/

    function test_fundReserveRepaysDebtAndReservesCash() public {
        uint256 assets = 2_000_000e6;
        uint256 debtSharesBefore = _originationBorrowShares();
        uint256 othersLimitBefore = strategy.availableWithdrawLimit(alice);
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        vm.prank(settler);
        auction.fundReserve(assets);

        assertEq(auction.reserve(), assets, "reserve raised");
        assertEq(USD3(address(strategy)).auctionReservedLiquidity(), assets);
        assertEq(underlyingAsset.balanceOf(settler), settlerBefore - assets, "pulled from the settler");
        assertLt(_originationBorrowShares(), debtSharesBefore, "repayment applied to the origination debt");
        assertApproxEqAbs(
            strategy.availableWithdrawLimit(alice), othersLimitBefore, 2, "repaid cash is not open to other holders"
        );
        assertApproxEqAbs(strategy.availableWithdrawLimit(address(auction)), assets, 2, "the auction may take it");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(underlyingAsset.allowance(address(auction), IMorphoCredit(address(morphoCredit)).helper()), 0);

        // Funding again adds to the reserve.
        vm.prank(settler);
        auction.fundReserve(1_000_000e6);
        assertEq(auction.reserve(), assets + 1_000_000e6);
    }

    function test_releaseReserveReturnsCashToHolders() public {
        vm.prank(settler);
        auction.fundReserve(2_000_000e6);
        uint256 othersLimitBefore = strategy.availableWithdrawLimit(alice);

        vm.prank(admin);
        auction.releaseReserve(500_000e6);

        assertEq(auction.reserve(), 1_500_000e6);
        assertApproxEqAbs(strategy.availableWithdrawLimit(alice), othersLimitBefore + 500_000e6, 2, "released");

        vm.prank(admin);
        vm.expectRevert();
        auction.releaseReserve(1_500_000e6 + 1);
    }

    function test_reserveCarriesOverToLaterRounds() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 reserve = auction.quote(1_000_000e6, 200) + auction.quote(500_000e6, 100) + 1_000e6;
        _open(reserve);
        _claim(a, _signPermit(aliceKey, alice, 1_000_000e6));
        uint256 left = auction.reserve();

        // The next round opens with no new funding and draws on what is left.
        vm.warp(block.timestamp + CLAIM_PERIOD + 1);
        round = uint64(block.timestamp);
        delete allocOwners;
        delete bids;
        delete sigs;
        delete allocated;
        uint256 b = _allocate(bob, bobKey, 500_000e6, 100, address(0));
        _open(0);
        uint256 payout = _claim(b, _signPermit(bobKey, bob, 500_000e6));
        assertEq(auction.reserve(), left - payout);
    }

    /*//////////////////////////////////////////////////////////////
                                 CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_claimPaysFromReserveAndBurnsAllShares() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _allocate(bob, bobKey, 500_000e6, 100, address(0));
        _open(_fundingForBook());

        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 reserveBefore = auction.reserve();
        uint256 supplyBefore = usd3.totalSupply();
        uint256 totalAssetsBefore = strategy.totalAssets();
        uint256 ppsBefore = strategy.convertToAssets(1e6);

        vm.prank(alice);
        usd3.approve(address(auction), 1_000_000e6);
        assertEq(_claim(a, ""), payout);

        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "every share sold is burned");
        assertEq(underlyingAsset.balanceOf(alice), payout, "seller paid NAV less discount");
        assertEq(auction.reserve(), reserveBefore - payout, "reserve drawn by the payout");
        assertEq(strategy.totalAssets(), totalAssetsBefore - payout, "only the payout left USD3");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
        assertGt(strategy.convertToAssets(1e6), ppsBefore, "the discount raises the price per share at once");
        assertTrue(auction.claimed(alice, bids[a]));
    }

    function test_earlierDiscountRaisesLaterPayouts() public {
        uint256 a = _allocate(alice, aliceKey, 2_000_000e6, 500, address(0));
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 100, address(0));
        _open(_fundingForBook());
        uint256 bobQuoteAtOpen = auction.quote(1_000_000e6, 100);

        _claim(a, _signPermit(aliceKey, alice, 2_000_000e6));
        uint256 bobPaid = _claim(b, _signPermit(bobKey, bob, 1_000_000e6));
        assertGt(bobPaid, bobQuoteAtOpen, "Alice's burned discount accrues to Bob before he sells");
    }

    function test_claimWithPermitInOneTransaction() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        _claim(a, _signPermit(aliceKey, alice, 1_000_000e6));
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6);
    }

    function test_permitSubmittedByAnyoneFirstStillClaims() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        bytes memory auth = _signPermit(aliceKey, alice, 1_000_000e6);
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(auth, (uint256, uint8, bytes32, bytes32));
        IERC20Permit(address(usd3)).permit(alice, address(auction), 1_000_000e6, deadline, v, r, s);

        _claim(a, auth);
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6);
    }

    function test_allocationIsClaimedOnceInFull() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        _claim(a, "");
        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6, "whole allocation sold in one claim");
        assertTrue(auction.claimed(alice, bids[a]));

        IUSD3RedemptionAuction.Claim memory c = _c(a);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.AlreadyClaimed.selector);
        auction.claim(c, "");
    }

    function test_holderShortOfTheirAllocationCannotClaim() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.startPrank(alice);
        usd3.approve(address(auction), type(uint256).max);
        usd3.transfer(makeAddr("elsewhere"), SHARES - 999_999e6);
        vm.stopPrank();

        IUSD3RedemptionAuction.Claim memory c = _c(a);
        vm.prank(alice);
        vm.expectRevert();
        auction.claim(c, "");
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
        auction.claim(_c(a), "");

        // Alice cannot improve her terms: they are part of what she signed.
        IUSD3RedemptionAuction.Claim memory better = _c(a);
        better.bid.discountBps = 0;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.BadSignature.selector);
        auction.claim(better, "");

        // Nor claim more than 3Jane allocated: the allocation is part of the leaf.
        IUSD3RedemptionAuction.Claim memory more = _c(a);
        more.allocated = 2_000_000e6;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(more, "");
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
        auction.claim(_c(a), "");

        // ...and the signed terms are not in the root.
        IUSD3RedemptionAuction.Claim memory c = _c(a);
        c.bid = signed;
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(c, "");
    }

    function test_allocationAboveSignedSizeIsRejected() public {
        uint256 a = _allocatePart(alice, aliceKey, 1_000_000e6, 1_500_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        IUSD3RedemptionAuction.Claim memory c = _c(a);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidClaim.selector);
        auction.claim(c, "");
    }

    function test_twoLeavesForOneBidNeverSellMoreThanSigned() public {
        uint256 a = _allocatePart(alice, aliceKey, 1_000_000e6, 800_000e6, 200, address(0));
        uint256 dup = _addLeaf(alice, bids[a], sigs[a], 700_000e6);
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        _claim(a, "");
        // The second leaf is for the same signed bid, which can only be claimed once.
        IUSD3RedemptionAuction.Claim memory c = _c(dup);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.AlreadyClaimed.selector);
        auction.claim(c, "");
        assertEq(usd3.balanceOf(alice), SHARES - 800_000e6, "sold only the first leaf");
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
        uint256 payout = auction.quote(1_000_000e6, 200);
        vm.startPrank(signer);
        wallet.execute(address(usd3), abi.encodeCall(IERC20.approve, (address(auction), 1_000_000e6)));
        wallet.execute(address(auction), abi.encodeCall(IUSD3RedemptionAuction.claim, (c, "")));
        vm.stopPrank();

        assertEq(usd3.balanceOf(address(wallet)), 0);
        assertEq(underlyingAsset.balanceOf(address(wallet)), payout, "wallet paid");
    }

    function test_claimPeriodExpiryLeavesReserveInPlace() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 reserve = _fundingForBook();
        _open(reserve);

        vm.warp(block.timestamp + CLAIM_PERIOD + 1);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        auction.claim(_c(a), "");
        assertEq(auction.reserve(), reserve, "unclaimed reserve stays for later rounds");
    }

    function test_unopenedRoundRejectsClaims() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 reserve = _fundingForBook();
        vm.prank(settler);
        auction.fundReserve(reserve);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        auction.claim(_c(a), "");
    }

    function test_movedFundsOnlyFailTheirOwnClaim() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES);

        vm.prank(alice);
        vm.expectRevert();
        auction.claim(_c(a), "");

        _claim(b, _signPermit(bobKey, bob, 1_000_000e6));
        assertEq(usd3.balanceOf(bob), SHARES - 1_000_000e6, "others unaffected");
    }

    function test_claimBeyondReserveReverts() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        _open(auction.quote(500_000e6, 200));
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);

        IUSD3RedemptionAuction.Claim memory c = _c(a);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientReserve.selector);
        auction.claim(c, "");
    }

    /*//////////////////////////////////////////////////////////////
                               OPEN ROUND
    //////////////////////////////////////////////////////////////*/

    function test_openRoundChecks() public {
        _allocate(alice, aliceKey, 1_000_000e6, 200, address(0));
        bytes32 root = _root();
        vm.startPrank(settler);

        vm.expectRevert(IUSD3RedemptionAuction.RoundNotOver.selector);
        auction.openRound(uint64(block.timestamp + 1), root);

        vm.expectRevert(IUSD3RedemptionAuction.InvalidConfig.selector);
        auction.openRound(round, bytes32(0));

        auction.openRound(round, root);
        vm.expectRevert(IUSD3RedemptionAuction.RoundAlreadyOpened.selector);
        auction.openRound(round, root);
        vm.stopPrank();

        assertEq(auction.getRound(round).root, root);
        assertEq(auction.getRound(round).deadline, block.timestamp + CLAIM_PERIOD);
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

    function test_sourceDeliversThroughFlashLoanAndOwnerIsPaid() public {
        MockRedemptionSource source = _listedSource();
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        _open(_fundingForBook());
        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 reserveBefore = auction.reserve();
        uint256 supplyBefore = usd3.totalSupply();
        uint256 morphoBefore = underlyingAsset.balanceOf(address(morpho));

        assertEq(_claim(b, hex"c0ffee"), payout);

        assertEq(underlyingAsset.balanceOf(bob), payout, "payout reached the owner via the source");
        assertEq(auction.reserve(), reserveBefore - payout, "reserve drawn by the payout");
        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "every delivered share is burned");
        assertEq(underlyingAsset.balanceOf(address(morpho)), morphoBefore, "flash loan repaid");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
        assertEq(source.lastAuth(), hex"c0ffee", "auth passed through");
        assertEq(underlyingAsset.allowance(address(auction), address(source)), 0, "approval revoked");
        assertEq(underlyingAsset.allowance(address(auction), address(morpho)), 0, "flash loan allowance spent");
    }

    function test_shortDeliveryReverts() public {
        MockRedemptionSource source = _listedSource();
        source.setShort(true);
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        _open(_fundingForBook());

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IUSD3RedemptionAuction.ShortDelivery.selector, address(source)));
        auction.claim(_c(b), "");
    }

    function test_unlistedSourceIsRejected() public {
        MockRedemptionSource source = new MockRedemptionSource(usd3, IERC20(address(underlyingAsset)));
        uint256 b = _allocate(bob, bobKey, 1_000_000e6, 200, address(source));
        _open(_fundingForBook());

        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.UnknownSource.selector);
        auction.claim(_c(b), "");
    }

    function test_flashLoanCallbackOnlyFromMorpho() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotMorpho.selector);
        auction.onMorphoFlashLoan(1e6, "");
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
        auction.claim(_c(a), "");
    }

    function test_rejectsDiscountAboveMax() public {
        uint256 a = _allocate(alice, aliceKey, 1_000_000e6, MAX_DISCOUNT + 1, address(0));
        _open(_fundingForBook());
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.claim(_c(a), "");
    }

    function test_accessControl() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotSettler.selector);
        auction.openRound(round, bytes32(uint256(1)));
        vm.expectRevert(IUSD3RedemptionAuction.NotSettler.selector);
        auction.fundReserve(1e6);

        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.releaseReserve(0);
        vm.prank(settler);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.releaseReserve(0);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setBorrower(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSettler(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(alice, true);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setClaimPeriod(1 days);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.transferOwnership(alice);

        vm.startPrank(admin);
        auction.setBorrower(bob);
        auction.setSettler(alice);
        auction.setSource(bob, true);
        auction.setClaimPeriod(3 days);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setSettler(address(0));
        auction.transferOwnership(bob);
        vm.stopPrank();
        assertEq(auction.borrower(), bob);
        assertEq(auction.settler(), alice);
        assertTrue(auction.isSource(bob));
        assertEq(auction.claimPeriod(), 3 days);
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
        uint256 reserve = _fundingForBook();
        _open(reserve);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 totalAssetsBefore = strategy.totalAssets();
        uint256 navOfShares = strategy.convertToAssets(shares0) + strategy.convertToAssets(shares1);

        uint256 paid = _claim(a, _signPermit(aliceKey, alice, shares0));
        paid += _claim(b, _signPermit(bobKey, bob, shares1));

        assertLe(paid, navOfShares, "sellers never receive more than NAV");
        assertEq(reserve - auction.reserve(), paid, "reserve drawn by exactly what was paid");
        assertEq(strategy.totalAssets(), totalAssetsBefore - paid, "only the payouts left USD3");
        assertEq(usd3.totalSupply(), supplyBefore - shares0 - shares1, "every share sold is burned");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
        assertEq(underlyingAsset.balanceOf(alice) + underlyingAsset.balanceOf(bob), paid);
    }
}
