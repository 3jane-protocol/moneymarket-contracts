// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./utils/Setup.sol";
import {USD3RedemptionAuction, IPermit2} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {Permit2Bytecode} from "./utils/Permit2Bytecode.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1271} from "../../../lib/openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "../../../lib/openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @dev Minimal ERC-1271 wallet: valid when the single owner key signed the digest.
contract MockSmartWallet is IERC1271 {
    address public immutable signer;

    constructor(address _signer) {
        signer = _signer;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        return ECDSA.recover(hash, signature) == signer ? IERC1271.isValidSignature.selector : bytes4(0);
    }

    function approve(IERC20 token, address spender, uint256 amount) external {
        token.approve(spender, amount);
    }
}

interface IPermit2Nonces {
    function invalidateUnorderedNonces(uint256 wordPos, uint256 mask) external;
}

contract USD3RedemptionAuctionTest is Setup {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    USD3RedemptionAuction internal auction;
    IERC20 internal usd3;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal sink = makeAddr("sink");

    address internal alice;
    uint256 internal aliceKey;
    address internal bob;
    uint256 internal bobKey;
    address internal charlie;
    uint256 internal charlieKey;
    address internal dave;
    uint256 internal daveKey;

    uint64 internal batch;
    uint256 internal constant SHARES = 4_000_000e6;

    function setUp() public override {
        super.setUp();
        usd3 = IERC20(address(strategy));

        vm.etch(PERMIT2, Permit2Bytecode.RUNTIME);
        auction = new USD3RedemptionAuction(
            usd3, IERC20(address(underlyingAsset)), IPermit2(PERMIT2), 25, 1_000, sink, admin
        );
        bytes32 settlerRole = auction.SETTLER_ROLE();
        vm.prank(admin);
        auction.grantRole(settlerRole, settler);

        (alice, aliceKey) = makeAddrAndKey("alice");
        (bob, bobKey) = makeAddrAndKey("bob");
        (charlie, charlieKey) = makeAddrAndKey("charlie");
        (dave, daveKey) = makeAddrAndKey("dave");
        _fundHolder(alice);
        _fundHolder(bob);
        _fundHolder(charlie);
        _fundHolder(dave);

        deal(address(underlyingAsset), settler, 100_000_000e6);
        vm.prank(settler);
        underlyingAsset.approve(address(auction), type(uint256).max);

        batch = uint64(block.timestamp + 1 days);
    }

    /*//////////////////////////////////////////////////////////////
                               ALLOCATION
    //////////////////////////////////////////////////////////////*/

    function test_fillsDeepestFirstAndSplitsMarginalLevelProRata() public {
        // Deepest level (2%) fits in full, the 1.5% level is marginal, 0.75% gets nothing.
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](4);
        bids[0] = _signed(alice, aliceKey, 2_000_000e6, 200, 1);
        bids[1] = _signed(bob, bobKey, 3_000_000e6, 150, 1);
        bids[2] = _signed(charlie, charlieKey, 2_000_000e6, 150, 1);
        bids[3] = _signed(dave, daveKey, 4_000_000e6, 75, 1);

        uint256 cap = 5_000_000e6;
        uint256 aliceQuote = auction.quote(2_000_000e6, 200);
        (uint256 spent, uint256 bought) = _settle(bids, cap);

        assertLe(spent, cap, "spent within cap");
        assertApproxEqAbs(spent, cap, 10, "marginal level absorbs the rest of the cap");
        assertEq(underlyingAsset.balanceOf(alice), aliceQuote, "alice filled in full at her discount");
        assertEq(usd3.balanceOf(alice), SHARES - 2_000_000e6, "alice delivered her whole bid");

        uint256 bobPaid = underlyingAsset.balanceOf(bob);
        uint256 charliePaid = underlyingAsset.balanceOf(charlie);
        assertApproxEqRel(bobPaid * 2, charliePaid * 3, 1e12, "marginal level splits 60/40 by eligible size");
        assertApproxEqAbs(bobPaid + charliePaid, cap - aliceQuote, 10, "marginal level spends the remainder");

        assertEq(underlyingAsset.balanceOf(dave), 0, "shallower level unfilled");
        assertEq(usd3.balanceOf(dave), SHARES, "unfilled holder keeps their USD3");
        assertEq(usd3.balanceOf(sink), bought, "bought USD3 delivered to sink");
        assertEq(auction.lastSettledBatch(), batch);
    }

    function test_everyLevelFillsWhenCapCoversBook() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](2);
        bids[0] = _signed(alice, aliceKey, 1_000_000e6, 100, 1);
        bids[1] = _signed(bob, bobKey, 1_000_000e6, 0, 1);

        uint256 expected = auction.quote(1_000_000e6, 100) + auction.quote(1_000_000e6, 0);
        (uint256 spent, uint256 bought) = _settle(bids, 10_000_000e6);

        assertEq(spent, expected, "only the cost of the book is pulled");
        assertEq(bought, 2_000_000e6);
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds no USDC after settlement");
    }

    function test_unfundedBidIsSkippedAndCashFlowsToNextLevel() public {
        // Alice moves all her USD3 away after signing: her level is skipped and Bob fills instead.
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](2);
        bids[0] = _signed(alice, aliceKey, 1_000_000e6, 300, 1);
        bids[1] = _signed(bob, bobKey, 1_000_000e6, 100, 1);
        vm.prank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES);

        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.Unfunded);
        _settleCommitted(bids, auction.quote(1_000_000e6, 100));

        assertEq(underlyingAsset.balanceOf(alice), 0);
        assertEq(underlyingAsset.balanceOf(bob), auction.quote(1_000_000e6, 100), "next level backfills");
    }

    function test_bidIsCappedAtBalanceAndAllowance() public {
        // Signed for 2M but only 1.5M left in the wallet and 1.2M approved: 1.2M is eligible.
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(alice, aliceKey, 2_000_000e6, 100, 1);
        vm.startPrank(alice);
        usd3.transfer(makeAddr("elsewhere"), SHARES - 1_500_000e6);
        usd3.approve(PERMIT2, 1_200_000e6);
        vm.stopPrank();

        (, uint256 bought) = _settle(bids, 10_000_000e6);

        assertEq(bought, 1_200_000e6, "fill limited to allowance");
        assertEq(usd3.balanceOf(alice), 300_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                               SIGNATURES
    //////////////////////////////////////////////////////////////*/

    function test_badSignatureAndPermit2CancelledNonceAreSkipped() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](3);
        bids[0] = _signed(alice, bobKey, 1_000_000e6, 200, 1); // signed by the wrong key
        bids[1] = _signed(bob, bobKey, 1_000_000e6, 150, 7);
        bids[2] = _signed(charlie, charlieKey, 1_000_000e6, 100, 1);
        vm.prank(bob);
        IPermit2Nonces(PERMIT2).invalidateUnorderedNonces(0, 1 << 7);

        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.BadSignature);
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, bob, 7, USD3RedemptionAuction.SkipReason.NonceUsed);
        _settleCommitted(bids, 10_000_000e6);

        assertEq(underlyingAsset.balanceOf(alice), 0);
        assertEq(underlyingAsset.balanceOf(bob), 0);
        assertEq(underlyingAsset.balanceOf(charlie), auction.quote(1_000_000e6, 100));
    }

    function test_smartWalletBidFills() public {
        (address walletSigner, uint256 walletKey) = makeAddrAndKey("walletSigner");
        MockSmartWallet wallet = new MockSmartWallet(walletSigner);
        vm.prank(alice);
        usd3.transfer(address(wallet), 1_000_000e6);
        wallet.approve(usd3, PERMIT2, type(uint256).max);

        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(address(wallet), walletKey, 1_000_000e6, 50, 1);
        _settle(bids, 10_000_000e6);

        assertEq(underlyingAsset.balanceOf(address(wallet)), auction.quote(1_000_000e6, 50));
        assertEq(usd3.balanceOf(address(wallet)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                PAYOUTS
    //////////////////////////////////////////////////////////////*/

    function test_failedUsdcPayoutIsOwedAndWithdrawable() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(alice, aliceKey, 1_000_000e6, 100, 1);
        uint256 owed = auction.quote(1_000_000e6, 100);
        vm.mockCallRevert(address(underlyingAsset), abi.encodeCall(IERC20.transfer, (alice, owed)), "blacklisted");

        _settle(bids, 10_000_000e6);
        assertEq(auction.owedUsdc(alice), owed);
        assertEq(usd3.balanceOf(sink), 1_000_000e6, "USD3 still delivered");

        vm.clearMockedCalls();
        address recovery = makeAddr("recovery");
        vm.prank(alice);
        auction.withdrawOwed(recovery);
        assertEq(underlyingAsset.balanceOf(recovery), owed);
        assertEq(auction.owedUsdc(alice), 0);
    }

    function test_expiredBidIsSkipped() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(alice, aliceKey, 1_000_000e6, 100, 1);
        bids[0].bid.deadline = batch - 1;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, auction.hashBid(bids[0].bid));
        bids[0].signature = abi.encodePacked(r, s, v);

        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.Expired);
        (, uint256 bought) = _settleCommitted(bids, 10_000_000e6);
        assertEq(bought, 0);
    }

    function test_partlyFilledBidCannotBeReusedNextBatch() public {
        // Alice's 2M bid fills half; her nonce is spent, so the same signature cannot sell the rest later.
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(alice, aliceKey, 2_000_000e6, 100, 1);
        (, uint256 bought) = _settle(bids, auction.quote(1_000_000e6, 100));
        assertApproxEqAbs(bought, 1_000_000e6, 1);

        batch += 7 days;
        bids[0] = _signed(alice, aliceKey, 2_000_000e6, 100, 1);
        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.NonceUsed);
        (, bought) = _settleCommitted(bids, 10_000_000e6);
        assertEq(bought, 0);
    }

    function test_bidSignedForAnotherSpenderIsSkipped() public {
        // A signature over the same bid but a different spender (another auction) does not verify here.
        USD3RedemptionAuction other = new USD3RedemptionAuction(
            usd3, IERC20(address(underlyingAsset)), IPermit2(PERMIT2), 25, 1_000, sink, admin
        );
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](1);
        bids[0] = _signed(alice, aliceKey, 1_000_000e6, 100, 1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, other.hashBid(bids[0].bid));
        bids[0].signature = abi.encodePacked(r, s, v);

        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.BadSignature);
        _settleCommitted(bids, 10_000_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_revertsOnSettlerErrors() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](2);
        _commit();
        vm.startPrank(settler);

        bids[0] = _signed(alice, aliceKey, 1e6, 100, 1);
        bids[1] = _signed(bob, bobKey, 1e6, 150, 1);
        vm.expectRevert(abi.encodeWithSelector(USD3RedemptionAuction.NotSorted.selector, 1));
        auction.settle(batch, bids, 1e12);

        bids[1] = _signed(alice, aliceKey, 1e6, 50, 2);
        vm.expectRevert(abi.encodeWithSelector(USD3RedemptionAuction.DuplicateOwner.selector, 1));
        auction.settle(batch, bids, 1e12);

        bids[1] = _signed(bob, bobKey, 1e6, 60, 1);
        vm.expectRevert(abi.encodeWithSelector(USD3RedemptionAuction.InvalidDiscount.selector, 1));
        auction.settle(batch, bids, 1e12);

        bids[1] = _signedFor(bob, bobKey, 1e6, 50, batch + 1, 1);
        vm.expectRevert(abi.encodeWithSelector(USD3RedemptionAuction.WrongBatch.selector, 1));
        auction.settle(batch, bids, 1e12);
        vm.stopPrank();
    }

    function test_batchLifecycleGuards() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](0);

        vm.prank(settler);
        vm.expectRevert(USD3RedemptionAuction.BatchNotClosed.selector);
        auction.commitBook(batch, bytes32(uint256(1)));

        vm.warp(batch);
        vm.prank(settler);
        vm.expectRevert(USD3RedemptionAuction.BookNotCommitted.selector);
        auction.settle(batch, bids, 0);

        _commit();
        vm.prank(settler);
        auction.settle(batch, bids, 0);

        vm.prank(settler);
        vm.expectRevert(USD3RedemptionAuction.BatchAlreadySettled.selector);
        auction.settle(batch, bids, 0);
    }

    function test_revertsWhileLossIsPending() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](0);
        _commit();
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(uint256(0)));

        vm.prank(settler);
        vm.expectRevert(USD3RedemptionAuction.PendingLoss.selector);
        auction.settle(batch, bids, 0);
    }

    function test_onlySettlerCanSettle() public {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](0);
        _commit();
        vm.expectRevert();
        auction.settle(batch, bids, 0);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_spendNeverExceedsCap(uint256 cap, uint16 d0, uint16 d1, uint16 d2, uint96 s0, uint96 s1) public {
        cap = bound(cap, 0, 20_000_000e6);
        uint16[3] memory d =
            [uint16(bound(d0, 0, 40)) * 25, uint16(bound(d1, 0, 40)) * 25, uint16(bound(d2, 0, 40)) * 25];
        // sort descending
        for (uint256 i; i < 3; ++i) {
            for (uint256 j = i + 1; j < 3; ++j) {
                if (d[j] > d[i]) (d[i], d[j]) = (d[j], d[i]);
            }
        }
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](3);
        bids[0] = _signed(alice, aliceKey, bound(s0, 1, SHARES), d[0], 1);
        bids[1] = _signed(bob, bobKey, bound(s1, 1, SHARES), d[1], 1);
        bids[2] = _signed(charlie, charlieKey, SHARES, d[2], 1);

        uint256 settlerBefore = underlyingAsset.balanceOf(settler);
        (uint256 spent, uint256 bought) = _settle(bids, cap);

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
        usd3.approve(PERMIT2, type(uint256).max);
        // Leave the holder with no USDC so payouts are measured from zero.
        underlyingAsset.transfer(makeAddr("burn"), underlyingAsset.balanceOf(holder));
        vm.stopPrank();
    }

    function _signed(address owner, uint256 key, uint256 shares, uint16 discountBps, uint256 nonce)
        internal
        view
        returns (USD3RedemptionAuction.SignedBid memory)
    {
        return _signedFor(owner, key, shares, discountBps, batch, nonce);
    }

    function _signedFor(address owner, uint256 key, uint256 shares, uint16 discountBps, uint64 forBatch, uint256 nonce)
        internal
        view
        returns (USD3RedemptionAuction.SignedBid memory sb)
    {
        sb.bid = USD3RedemptionAuction.Bid({
            owner: owner,
            shares: shares,
            discountBps: discountBps,
            batch: forBatch,
            nonce: nonce,
            deadline: uint256(forBatch) + 7 days
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, auction.hashBid(sb.bid));
        sb.signature = abi.encodePacked(r, s, v);
    }

    function _commit() internal {
        vm.warp(batch);
        vm.prank(settler);
        auction.commitBook(batch, keccak256("book"));
    }

    function _settle(USD3RedemptionAuction.SignedBid[] memory bids, uint256 cap)
        internal
        returns (uint256 spent, uint256 bought)
    {
        _commit();
        return _settleCommitted(bids, cap);
    }

    function _settleCommitted(USD3RedemptionAuction.SignedBid[] memory bids, uint256 cap)
        internal
        returns (uint256 spent, uint256 bought)
    {
        vm.prank(settler);
        (spent, bought) = auction.settle(batch, bids, cap);
    }
}
