// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionV2Fixture} from "./utils/RedemptionAuctionV2Fixture.sol";
import {MockMorphoBlue} from "./mocks/MockMorphoBlue.sol";
import {USD3} from "../../../src/usd3/USD3.sol";
import {USD3RedemptionAuctionV2} from "../../../src/usd3/USD3RedemptionAuctionV2.sol";
import {IUSD3RedemptionAuctionV2} from "../../../src/usd3/interfaces/IUSD3RedemptionAuctionV2.sol";
import {Initializable} from "../../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MarketParams} from "../../../src/interfaces/IMorpho.sol";
import {ErrorsLib} from "../../../src/libraries/ErrorsLib.sol";

/// @dev A contract holder with a loop that claims from inside its own Morpho Blue flash loan, or claims twice in one
/// transaction.
contract FlashClaimer {
    USD3RedemptionAuctionV2 internal immutable auction;
    MockMorphoBlue internal immutable morpho;
    IERC20 internal immutable usdc;

    uint64 internal round;
    uint256 internal allocation;
    uint16 internal discountBps;
    address internal source;
    uint256 internal shares;
    bytes32[] internal proof;

    constructor(USD3RedemptionAuctionV2 auction_, MockMorphoBlue morpho_, IERC20 usdc_) {
        auction = auction_;
        morpho = morpho_;
        usdc = usdc_;
    }

    function set(
        uint64 round_,
        uint256 allocation_,
        uint16 discountBps_,
        address source_,
        uint256 shares_,
        bytes32[] memory proof_
    ) external {
        (round, allocation, discountBps, source, shares, proof) =
        (round_, allocation_, discountBps_, source_, shares_, proof_);
    }

    function claimInsideFlashLoan(uint256 outer) external {
        morpho.flashLoan(address(usdc), outer, "");
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata) external {
        auction.claim(round, allocation, discountBps, source, shares, proof);
        usdc.approve(address(morpho), assets);
    }

    function claimTwice() external {
        auction.claim(round, allocation, discountBps, source, shares, proof);
        auction.claim(round, allocation, discountBps, source, shares, proof);
    }
}

contract USD3RedemptionAuctionV2Test is RedemptionAuctionV2Fixture {
    address internal alice = makeAddr("v2-alice");
    address internal bob = makeAddr("v2-bob");
    address internal looper = makeAddr("v2-looper");

    uint256 internal constant HOLDING = 4_000_000e6;
    uint256 internal constant COLLATERAL = 1_000_000e6;
    uint256 internal constant DEBT = 900_000e6; // 90% LTV at NAV 1, under the 91.5% LLTV
    uint256 internal constant CASH = 5_000_000e6;

    function setUp() public override {
        super.setUp();
        _fundHolder(alice, HOLDING);
        _fundHolder(bob, HOLDING);
        _fundHolder(makeAddr("v2-vaultHolder"), 3 * HOLDING);
        _openLoop(looper, COLLATERAL, DEBT);
        _leaveDrawableCash(CASH);
    }

    /*//////////////////////////////////////////////////////////////
                               WALLET CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_walletClaimIsPaidFromUsd3Cash() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 500_000e6, 100, false);
        _open();

        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 nav = strategy.previewRedeem(1_000_000e6);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 cashBefore = _drawableCash();
        uint256 ppsBefore = strategy.convertToAssets(1e6);

        assertEq(_auctionUsdc(), 0, "auction is never funded");
        assertEq(_claim(a), payout);

        assertEq(underlyingAsset.balanceOf(alice), payout, "paid NAV less discount");
        assertEq(usd3.balanceOf(alice), HOLDING - 1_000_000e6, "shares taken");
        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "all shares redeemed");
        assertEq(cashBefore - _drawableCash(), nav, "USD3 paid the NAV");
        assertEq(_auctionUsdc(), nav - payout, "spread stays as USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
        assertEq(auction.claimedShares(_leaf(a)), 1_000_000e6);
        (,, uint256 drawn) = auction.rounds(round);
        assertEq(drawn, nav, "round counts the redeemed NAV");
        assertGe(strategy.convertToAssets(1e6), ppsBefore, "holders are not diluted");

        assertEq(auction.sweepSpread(), nav - payout);
        assertEq(underlyingAsset.balanceOf(sealSafe), nav - payout, "spread swept to the recipient");
        assertEq(_auctionUsdc(), 0);
    }

    function test_zeroDiscountWalletClaimPaysTheFullNav() public {
        uint256 a = _allocate(alice, 1_000_000e6, 0, false);
        _allocate(bob, 1e6, 0, false);
        _open();
        uint256 nav = strategy.convertToAssets(1_000_000e6);
        assertEq(_claim(a), nav);
        assertEq(underlyingAsset.balanceOf(alice), nav);
        assertEq(_auctionUsdc(), 0, "no spread");
        (,, uint256 drawn) = auction.rounds(round);
        assertEq(drawn, nav);
    }

    /*//////////////////////////////////////////////////////////////
                               LOOPER CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_looperClaimIsFlashFunded() public {
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        _allocate(bob, 1e6, 100, false);
        _open();

        uint256 payout = auction.quote(COLLATERAL, 200);
        uint256 nav = strategy.previewRedeem(COLLATERAL);
        uint256 cashBefore = _drawableCash();
        uint256 lenderBefore = underlyingAsset.balanceOf(address(morpho));

        assertEq(_claim(l), payout);

        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        (,, uint128 collateral) = morpho.position(unwinder.marketId(), looper);
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(underlyingAsset.balanceOf(looper), payout, "looper ends with the full sale value");
        assertEq(cashBefore - _drawableCash(), nav, "USD3 paid the NAV");
        // Morpho holds the repaid debt and the flash loan came back in full.
        assertEq(underlyingAsset.balanceOf(address(morpho)), lenderBefore + DEBT, "flash loan repaid");
        assertEq(_auctionUsdc(), nav - payout, "only the spread stays here");
        assertEq(underlyingAsset.allowance(address(auction), address(morpho)), 0, "approval spent");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
    }

    function test_looperPartialClaimStaysHealthy() public {
        uint256 l = _allocate(looper, COLLATERAL / 2, 200, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        uint256 payout = auction.quote(COLLATERAL / 2, 200);
        uint256 nav = strategy.previewRedeem(COLLATERAL / 2);

        _claim(l);

        assertApproxEqAbs(morpho.borrowAssets(params, looper), DEBT - payout, 2, "payout went to the debt");
        (,, uint128 collateral) = morpho.position(unwinder.marketId(), looper);
        assertEq(collateral, COLLATERAL / 2);
        assertGe(uint256(collateral) * 0.915e18 / 1e18, morpho.borrowAssets(params, looper), "still healthy");
        assertEq(_auctionUsdc(), nav - payout, "only the spread stays here");
    }

    function test_unauthorizedLooperReverts() public {
        address stranger = makeAddr("v2-stranger");
        _fundHolder(stranger, COLLATERAL);
        vm.startPrank(stranger);
        usd3.approve(address(morpho), COLLATERAL);
        morpho.supplyCollateral(params, COLLATERAL, stranger);
        vm.stopPrank();
        uint256 s = _allocate(stranger, COLLATERAL, 200, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.expectRevert(MockMorphoBlue.Unauthorized.selector);
        _claim(s);
    }

    /*//////////////////////////////////////////////////////////////
                  SOURCE AT CLAIM TIME AND PARTIAL CLAIMS
    //////////////////////////////////////////////////////////////*/

    /// @dev One allocation sized from wallet plus loop, sold from both: part from the wallet, the rest from the loop.
    function test_splitClaimAcrossWalletAndLoop() public {
        address mixed = makeAddr("v2-mixed");
        _fundHolder(mixed, 600_000e6);
        _openLoop(mixed, 400_000e6, 300_000e6);
        uint256 m = _allocate(mixed, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();

        uint256 walletPayout = _claimPart(m, address(0), 600_000e6);
        assertEq(auction.claimedShares(_leaf(m)), 600_000e6);
        uint256 loopPayout = _claimPart(m, address(unwinder), 400_000e6);

        assertEq(walletPayout, auction.quote(600_000e6, 200));
        assertEq(loopPayout, auction.quote(400_000e6, 200));
        assertEq(auction.claimedShares(_leaf(m)), 1_000_000e6, "allocation used up");
        assertEq(usd3.balanceOf(mixed), 0, "wallet sold");
        (,, uint128 collateral) = morpho.position(unwinder.marketId(), mixed);
        assertEq(collateral, 0, "loop unwound");
        assertEq(morpho.borrowAssets(params, mixed), 0, "loop debt repaid");
        // Holds the 300k borrowed earlier plus the wallet payout plus what the loop payout left after the debt.
        assertEq(underlyingAsset.balanceOf(mixed), 300_000e6 + walletPayout + loopPayout - 300_000e6);

        vm.expectRevert(IUSD3RedemptionAuctionV2.ExceedsAllocation.selector);
        _claimPart(m, address(0), 1e6);
    }

    /// @dev A looper who closed their loop after the round was posted still claims, from the wallet.
    function test_loopAllocationClaimsFromTheWalletAfterTheLoopCloses() public {
        uint256 l = _allocate(looper, COLLATERAL / 2, 200, true);
        _allocate(bob, 1e6, 100, false);
        _open();

        // The looper repays and withdraws their collateral themselves.
        deal(address(underlyingAsset), looper, DEBT);
        vm.startPrank(looper);
        underlyingAsset.approve(address(morpho), DEBT);
        (, uint128 borrowShares,) = morpho.position(unwinder.marketId(), looper);
        morpho.repay(params, 0, borrowShares, looper, "");
        morpho.withdrawCollateral(params, COLLATERAL, looper, looper);
        usd3.approve(address(auction), type(uint256).max);
        vm.stopPrank();

        assertEq(_claimPart(l, address(0), COLLATERAL / 2), auction.quote(COLLATERAL / 2, 200));
        assertEq(usd3.balanceOf(looper), COLLATERAL / 2);
    }

    /*//////////////////////////////////////////////////////////////
                      EPOCH 1: A BIG LOOP CLAIM, NO FUNDING
    //////////////////////////////////////////////////////////////*/

    /// @dev Epoch 1 on V1: the round was funded with its budget (the NAV of every allocation), but a V1 loop claim had
    /// to hand the looper's payout to the unwinder before redeeming, so the auction needed NAV + payout at once. The
    /// 1,879,970 USD3 loop allocation needed ~$4.49M while ~$2.41M was left, and failed unless it claimed first. In V2
    /// the auction holds no funding: the payout is flash-borrowed and repaid from the redemption of USD3's cash. This
    /// book has the same shape (one big loop plus wallets), the fence sits above USD3's cash as it did then, and every
    /// claim order clears as long as the round's NAV fits USD3's drawable cash.
    function _epoch1Book() internal returns (address bigLooper, uint256 payouts, uint256 nav) {
        bigLooper = makeAddr("v2-big-looper");
        uint256 bigLoop = 1_879_970e6;
        // ~74% LTV, as 0xf76b's position was.
        _openLoop(bigLooper, bigLoop, bigLoop * 74 / 100);

        _allocate(bigLooper, bigLoop, 50, true);
        _allocate(alice, 1_200_000e6, 300, false);
        _allocate(bob, 900_000e6, 150, false);
        _allocate(looper, COLLATERAL / 2, 100, true);
        _allocate(makeAddr("v2-vaultHolder"), 400_000e6, 50, false);
        for (uint256 i; i < book.length; ++i) {
            payouts += auction.quote(book[i].shares, book[i].discountBps);
            nav += strategy.previewRedeem(book[i].shares);
        }
        _fenceAboveCash(2_450_000e6);
        _open();
    }

    function test_epoch1_bigLoopFirst() public {
        _runEpoch1(_order(0, 1, 2, 3, 4));
    }

    function test_epoch1_bigLoopLast() public {
        _runEpoch1(_order(1, 2, 3, 4, 0));
    }

    function test_epoch1_bigLoopInTheMiddle() public {
        _runEpoch1(_order(2, 1, 0, 4, 3));
    }

    function testFuzz_epoch1_anyOrder(uint256 seed) public {
        uint256[] memory order = _order(0, 1, 2, 3, 4);
        for (uint256 i = order.length - 1; i > 0; --i) {
            uint256 j = uint256(keccak256(abi.encode(seed, i))) % (i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }
        _runEpoch1(order);
    }

    function _runEpoch1(uint256[] memory order) internal {
        (address bigLooper, uint256 payouts, uint256 nav) = _epoch1Book();
        uint256 cashBefore = _drawableCash();
        assertLe(nav, cashBefore, "the round fits USD3's cash");

        for (uint256 i; i < order.length; ++i) {
            _claim(order[i]);
            assertEq(usd3.balanceOf(address(auction)), 0, "auction never holds USD3");
            assertEq(strategy.availableWithdrawLimit(makeAddr("holder")), 0, "holders stay fenced out");
        }

        (,, uint128 collateral) = morpho.position(unwinder.marketId(), bigLooper);
        assertEq(collateral, 0, "big loop unwound");
        assertEq(morpho.borrowAssets(params, bigLooper), 0, "big loop's debt repaid");
        (,, uint256 drawn) = auction.rounds(round);
        assertApproxEqAbs(drawn, nav, book.length, "round counts the redeemed NAV");
        assertApproxEqAbs(cashBefore - _drawableCash(), nav, book.length, "USD3 cash paid the NAV");
        assertApproxEqAbs(_auctionUsdc(), nav - payouts, book.length, "only the spread stays here");
    }

    function _order(uint256 a, uint256 b, uint256 c, uint256 d, uint256 e) internal pure returns (uint256[] memory o) {
        o = new uint256[](5);
        (o[0], o[1], o[2], o[3], o[4]) = (a, b, c, d, e);
    }

    /*//////////////////////////////////////////////////////////////
                          USD3 CASH AND THE FENCE
    //////////////////////////////////////////////////////////////*/

    function test_claimDrawsFencedCashOnlyWhenBypassed() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _fenceAboveCash(1);
        _open();

        vm.prank(management);
        USD3(address(strategy)).setRingFenceBypass(address(auction), false);
        vm.expectRevert("ERC4626: redeem more than max");
        _claim(a);

        vm.prank(management);
        USD3(address(strategy)).setRingFenceBypass(address(auction), true);
        assertEq(_claim(a), auction.quote(1_000_000e6, 200));
    }

    function test_claimRevertsWhenUsd3CashIsShort() public {
        uint256 a = _allocate(makeAddr("v2-vaultHolder"), 3 * HOLDING, 0, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        assertGt(auction.quote(3 * HOLDING, 0), _drawableCash(), "allocation is above USD3's cash");
        vm.expectRevert("ERC4626: redeem more than max");
        _claim(a);
        assertEq(auction.claimedShares(_leaf(a)), 0, "the allocation stays open");
    }

    /*//////////////////////////////////////////////////////////////
                               ROUND CAP
    //////////////////////////////////////////////////////////////*/

    function test_roundCapBoundsRedeemedNav() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        uint256 b = _allocate(bob, 1_000_000e6, 200, false);
        _open();
        uint256 nav = strategy.previewRedeem(1_000_000e6);
        vm.prank(admin);
        auction.setRoundCap(nav + nav / 2);

        _claim(a);
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundCapExceeded.selector);
        _claim(b);

        vm.prank(admin);
        auction.setRoundCap(2 * nav);
        _claim(b);
        (,, uint256 drawn) = auction.rounds(round);
        assertEq(drawn, 2 * nav);
    }

    /// @dev A cap equal to the round's payouts is too small: each claim also redeems its spread from USD3.
    function test_roundCapCountsTheSpread() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        uint256 payout = auction.quote(1_000_000e6, 200);
        vm.prank(admin);
        auction.setRoundCap(payout);
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundCapExceeded.selector);
        _claim(a);
    }

    function test_zeroCapStopsClaims() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.prank(admin);
        auction.setRoundCap(0);
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundCapExceeded.selector);
        _claim(a);
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_rejectsClaimsOutsideTheRoot() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        bytes32[] memory proof = _proof(a);
        vm.startPrank(alice);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidProof.selector);
        auction.claim(round, 1_000_001e6, 200, address(0), 1e6, proof);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 100, address(0), 1e6, proof);
        vm.stopPrank();
        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 200, address(0), 1e6, proof);
    }

    function test_cannotClaimBeyondTheAllocation() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.expectRevert(IUSD3RedemptionAuctionV2.ExceedsAllocation.selector);
        _claimPart(a, address(0), 1_000_000e6 + 1);
        _claim(a);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ExceedsAllocation.selector);
        _claimPart(a, address(0), 1e6);
    }

    function test_minimumClaimUnlessItTakesTheRest() public {
        uint256 a = _allocate(alice, 10e6 + 500_000, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimTooSmall.selector);
        _claimPart(a, address(0), 1e6 - 1);
        _claimPart(a, address(0), 10e6);
        // The last 0.5 USD3 is below the minimum but is the rest of the allocation.
        _claimPart(a, address(0), 500_000);
        assertEq(auction.claimedShares(_leaf(a)), 10e6 + 500_000);
    }

    function test_smallAllocationClaimsInFull() public {
        uint256 a = _allocate(alice, 500_000, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        assertEq(_claim(a), auction.quote(500_000, 200));
    }

    function test_rejectsAfterDeadlineAndUnopenedRounds() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        bytes32[] memory proof = _proof(a);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        auction.claim(round, 1_000_000e6, 200, address(0), 1_000_000e6, proof);

        _open();
        vm.warp(block.timestamp + 1 days + 1);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        _claim(a);
    }

    function test_rejectsDiscountAboveTheMax() public {
        uint256 deep = _allocate(alice, 1_000_000e6, 801, false);
        uint256 atMax = _allocate(bob, 1_000_000e6, 800, false);
        uint256 loop = _allocate(looper, COLLATERAL / 2, 801, true);
        _open();
        assertEq(auction.MAX_DISCOUNT_BPS(), unwinder.maxDiscountBps(), "same floor as the unwinder");
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidDiscount.selector);
        _claim(deep);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidDiscount.selector);
        _claim(loop);
        assertEq(_claim(atMax), auction.quote(1_000_000e6, 800), "8% is allowed");
    }

    function test_rejectsUnknownSource() public {
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.prank(admin);
        auction.setSource(address(unwinder), false);
        vm.expectRevert(IUSD3RedemptionAuctionV2.UnknownSource.selector);
        _claim(l);
    }

    function test_rejectsWhileLossIsPending() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(strategy.totalAssets() - 3));
        vm.expectRevert(IUSD3RedemptionAuctionV2.PendingLoss.selector);
        _claim(a);
    }

    function test_flashCallbackOnlyFromMorphoForTheLoanInFlight() public {
        bytes memory data = abi.encode(address(unwinder), looper, COLLATERAL);
        vm.expectRevert(IUSD3RedemptionAuctionV2.UnexpectedCallback.selector);
        auction.onMorphoFlashLoan(1e6, data);
        vm.prank(address(morpho));
        vm.expectRevert(IUSD3RedemptionAuctionV2.UnexpectedCallback.selector);
        auction.onMorphoFlashLoan(1e6, data);
    }

    /*//////////////////////////////////////////////////////////////
                         PRODUCTION CONDITIONS
    //////////////////////////////////////////////////////////////*/

    /// @dev USD3's price per share rises during the week, so a cap sized to the NAV at posting is too small for the
    /// last claim. The cap needs headroom.
    function test_roundCapSizedAtPostingRevertsLastClaimAfterPpsRises() public {
        uint256 a = _allocate(alice, 1_000_000e6, 100, false);
        uint256 b = _allocate(bob, 1_000_000e6, 100, false);
        uint256 l = _allocate(looper, COLLATERAL, 100, true);
        _open();
        uint256 navAtPosting = strategy.previewRedeem(1_000_000e6) * 2 + strategy.previewRedeem(COLLATERAL);
        vm.prank(admin);
        auction.setRoundCap(navAtPosting);

        uint256 ppsBefore = strategy.convertToAssets(1e6);
        _raisePps(50);
        assertGt(strategy.convertToAssets(1e6), ppsBefore, "pps rose");

        _claim(a);
        _claim(l);
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundCapExceeded.selector);
        _claim(b);

        vm.prank(admin);
        auction.setRoundCap(navAtPosting * 101 / 100);
        _claim(b);
    }

    /// @dev Right after `report()`, each redemption rounds live NAV down, so only a few claims fit in that block before
    /// USD3's pending-loss predicate trips. Later blocks clear.
    function test_sameBlockClaimsAfterReportUntilPendingLoss() public {
        waUSDC.setRate(1.123456789123456789123456789e27);
        for (uint256 i; i < 20; ++i) {
            _allocate(makeAddr(string.concat("v2-sb-", vm.toString(i))), 10_000e6 + i * 7_777, 50, false);
        }
        for (uint256 i; i < 20; ++i) {
            _fundHolder(book[i].holder, book[i].shares);
        }
        _open();
        vm.prank(keeper);
        strategy.report();

        uint256 ok;
        for (uint256 i; i < 20; ++i) {
            if (strategy.nav() + 2 < strategy.totalAssets()) break;
            _claim(i);
            ++ok;
        }
        assertGe(ok, 1, "first claim after a report clears");
        if (ok < 20) {
            vm.expectRevert(IUSD3RedemptionAuctionV2.PendingLoss.selector);
            _claim(ok);
            vm.roll(block.number + 1);
            vm.prank(keeper);
            strategy.report();
            _claim(ok);
        }
    }

    /// @dev A claim whose NAV equals USD3's drawable cash exactly still clears with `maxLoss` 0.
    function test_claimDrainingExactlyAllDrawableCash() public {
        address whale = makeAddr("v2-vaultHolder");
        uint256 cash = _drawableCash();
        uint256 s = strategy.convertToShares(cash);
        while (strategy.previewRedeem(s + 1) <= cash) ++s;
        uint256 w = _allocate(whale, s, 100, false);
        _allocate(bob, 1e6, 100, false);
        _open();
        _claim(w);
        assertLe(_drawableCash(), 1, "cash drained");
    }

    /// @dev V1's repayment reverted while MorphoCredit was frozen (`_beforeRepay`); V2 only redeems, so claims still
    /// clear while the credit market is frozen or the protocol is paused.
    function test_claimsWorkWhileCreditMarketFrozenOrProtocolPaused() public {
        uint256 a = _allocate(alice, 500_000e6, 100, false);
        uint256 l = _allocate(looper, COLLATERAL, 100, true);
        _open();
        testProtocolConfig.setConfig(keccak256("IS_PAUSED"), 1);
        testProtocolConfig.setConfig(keccak256("CYCLE_DURATION"), 0);

        deal(address(waUSDC), address(this), 1e6);
        waUSDC.approve(address(helper), 1e6);
        MarketParams memory mp = strategy.marketParams();
        vm.expectRevert(ErrorsLib.MarketFrozen.selector);
        helper.repay(mp, 1e6, 0, origination, "");

        _claim(a);
        _claim(l);
    }

    /// @dev Odd sizes at every discount edge with a non-unit waUSDC rate: the round draws exactly the NAV and the
    /// spread is never negative.
    function test_oddSizesEveryDiscountSpreadNonNegative() public {
        waUSDC.setRate(1.0731234567891234567891e27);
        vm.prank(keeper);
        strategy.report();
        _raisePps(37);
        uint16[5] memory ds = [uint16(0), 1, 333, 799, 800];
        for (uint256 i; i < ds.length; ++i) {
            _allocate(alice, 1e6 + 7 * i + 3, ds[i], false);
            _allocate(looper, 1_234_567 + 11 * i, ds[i], true);
        }
        _open();
        for (uint256 i; i < book.length; ++i) {
            uint256 before = _auctionUsdc();
            (,, uint256 drawnBefore) = auction.rounds(round);
            uint256 nav = strategy.previewRedeem(book[i].shares);
            uint256 payout = _claim(i);
            (,, uint256 drawnAfter) = auction.rounds(round);
            assertEq(drawnAfter - drawnBefore, nav, "drawn is the NAV");
            assertEq(_auctionUsdc() - before, nav - payout, "spread");
            vm.roll(block.number + 1);
        }
    }

    /// @dev A looper pushed above the borrow limit by a recognised loss cannot sell part of the loop (Morpho's health
    /// check), but can sell all of it.
    function test_unhealthyLooperOnlyFullExit() public {
        address sick = makeAddr("v2-sick");
        uint256 coll = 1_000_000e6;
        _fundHolder(sick, coll);
        vm.startPrank(sick);
        usd3.approve(address(morpho), coll);
        morpho.supplyCollateral(params, coll, sick);
        morpho.borrow(params, strategy.convertToAssets(coll) * 915 / 1000, sick, sick);
        morpho.setAuthorization(address(unwinder), true);
        vm.stopPrank();
        uint256 s = _allocate(sick, coll, 100, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        waUSDC.setSharePrice(waUSDC.convertToAssets(1e6) * 985 / 1000);
        vm.prank(keeper);
        strategy.report();
        vm.expectRevert(MockMorphoBlue.Unhealthy.selector);
        _claimPart(s, address(unwinder), 100_000e6);
        _claim(s);
    }

    /// @dev The flash-loan guard holds when the claimer is itself inside a Morpho Blue flash loan.
    function test_claimFromInsideAnOuterMorphoFlashLoan() public {
        FlashClaimer fc = new FlashClaimer(auction, morpho, IERC20(address(underlyingAsset)));
        _openLoop(address(fc), 300_000e6, 200_000e6);
        uint256 i = _allocate(address(fc), 300_000e6, 100, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        fc.set(round, 300_000e6, 100, address(unwinder), 300_000e6, _proof(i));
        fc.claimInsideFlashLoan(1_000_000e6);
        assertEq(auction.claimedShares(_leaf(i)), 300_000e6);
    }

    /// @dev Two loop claims in one transaction each get their own flash loan.
    function test_twoLoopClaimsInOneTransaction() public {
        FlashClaimer fc = new FlashClaimer(auction, morpho, IERC20(address(underlyingAsset)));
        _openLoop(address(fc), 300_000e6, 200_000e6);
        uint256 i = _allocate(address(fc), 300_000e6, 100, true);
        _allocate(bob, 1e6, 100, false);
        _open();
        fc.set(round, 300_000e6, 100, address(unwinder), 150_000e6, _proof(i));
        fc.claimTwice();
        assertEq(auction.claimedShares(_leaf(i)), 300_000e6);
    }

    function test_deadlineBoundary() public {
        uint256 a = _allocate(alice, 300_000e6, 100, false);
        _allocate(bob, 1e6, 100, false);
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp));
        _claimPart(a, address(0), 100_000e6);
        vm.warp(block.timestamp + 1);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        _claimPart(a, address(0), 100_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                                 ROLES
    //////////////////////////////////////////////////////////////*/

    function test_initializeOnceAndNotOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        auction.initialize(admin, poster, sealSafe, ROUND_CAP);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        auctionImpl.initialize(admin, poster, sealSafe, ROUND_CAP);
        assertEq(auction.owner(), admin);
        assertEq(auction.rootPoster(), poster);
        assertEq(auction.spreadRecipient(), sealSafe);
        assertEq(auction.roundCap(), ROUND_CAP);
        assertEq(auction.morpho(), address(morpho));
    }

    function test_openRoundIsRootPosterOnlyAndOnce() public {
        _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        bytes32 root = _root();
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotRootPoster.selector);
        auction.openRound(round, root, uint64(block.timestamp + 1 days));
        vm.startPrank(poster);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidRound.selector);
        auction.openRound(round, bytes32(0), uint64(block.timestamp + 1 days));
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidRound.selector);
        auction.openRound(round, root, uint64(block.timestamp - 1));
        auction.openRound(round, root, uint64(block.timestamp + 1 days));
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundAlreadyOpened.selector);
        auction.openRound(round, root, uint64(block.timestamp + 2 days));
        vm.stopPrank();
    }

    function test_openRoundRejectsZeroDeadline() public {
        _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);
        bytes32 root = _root();
        vm.warp(0);
        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidRound.selector);
        auction.openRound(round, root, 0);
    }

    function test_closeRoundByRootPosterStopsClaimsImmediately() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        bytes32 root1 = _root();
        _open();

        // Partial claim before closing records drawn NAV.
        _claimPart(a, address(0), 200_000e6);
        (,, uint256 drawnBefore) = auction.rounds(round);
        assertGt(drawnBefore, 0);

        // Open a second round to verify closing round 1 leaves other rounds open.
        uint64 round2 = round + 1;
        bytes32 leaf2 = auction.leaf(round2, bob, 500_000e6, 100);
        vm.prank(poster);
        auction.openRound(round2, leaf2, uint64(block.timestamp + 1 days));

        vm.expectEmit(true, false, false, false, address(auction));
        emit IUSD3RedemptionAuctionV2.RoundClosed(round);
        vm.prank(poster);
        auction.closeRound(round);

        (bytes32 rootAfter, uint64 deadlineAfter, uint256 drawnAfter) = auction.rounds(round);
        assertEq(rootAfter, root1, "root preserved");
        assertEq(deadlineAfter, 0, "deadline zeroed");
        assertEq(drawnAfter, drawnBefore, "drawn preserved");

        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        _claimPart(a, address(0), 200_000e6);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        _claim(l);

        // Cannot reopen or close a closed round again.
        vm.startPrank(poster);
        vm.expectRevert(IUSD3RedemptionAuctionV2.RoundAlreadyOpened.selector);
        auction.openRound(round, root1, uint64(block.timestamp + 1 days));
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        auction.closeRound(round);
        vm.stopPrank();

        // Round 2 remains claimable.
        vm.prank(bob);
        auction.claim(round2, 500_000e6, 100, address(0), 500_000e6, new bytes32[](0));
        assertEq(auction.claimedShares(leaf2), 500_000e6);
    }

    function test_closeRoundByOwnerAndAuthGuards() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 1e6, 100, false);

        // Unopened round cannot be closed.
        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuctionV2.InvalidRound.selector);
        auction.closeRound(round);

        _open();

        // Unauthorized caller cannot close.
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotAuthorized.selector);
        auction.closeRound(round);

        // Owner can close immediately even after rootPoster is cleared.
        vm.startPrank(admin);
        auction.setRootPoster(address(0));
        vm.expectEmit(true, false, false, false, address(auction));
        emit IUSD3RedemptionAuctionV2.RoundClosed(round);
        auction.closeRound(round);
        vm.stopPrank();

        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        _claim(a);

        // Naturally expired round cannot be closed.
        uint64 round2 = round + 1;
        vm.prank(admin);
        auction.setRootPoster(poster);
        vm.startPrank(poster);
        auction.openRound(round2, auction.leaf(round2, bob, 1e6, 100), uint64(block.timestamp + 1 days));
        vm.warp(block.timestamp + 1 days + 1);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ClaimPeriodOver.selector);
        auction.closeRound(round2);
        vm.stopPrank();
    }

    function test_ownerOnlySetters() public {
        address stranger = makeAddr("v2-stranger");
        vm.startPrank(stranger);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.setSource(stranger, true);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.setRootPoster(stranger);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.setSpreadRecipient(stranger);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.setRoundCap(type(uint256).max);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.transferOwnership(stranger);
        vm.expectRevert(IUSD3RedemptionAuctionV2.NotOwner.selector);
        auction.withdraw(address(usd3), stranger, 1);
        vm.stopPrank();

        vm.startPrank(admin);
        auction.setSpreadRecipient(stranger);
        assertEq(auction.spreadRecipient(), stranger);
        vm.expectRevert(IUSD3RedemptionAuctionV2.ZeroAddress.selector);
        auction.setSpreadRecipient(address(0));
        auction.transferOwnership(stranger);
        vm.stopPrank();
        assertEq(auction.owner(), stranger);
    }

    function test_ownerWithdrawsStrayTokens() public {
        deal(address(underlyingAsset), address(auction), 123e6);
        vm.prank(admin);
        auction.withdraw(address(underlyingAsset), admin, 123e6);
        assertEq(underlyingAsset.balanceOf(admin), 123e6);
    }

    /// @dev Raises USD3's price per share by `bps` on the waUSDC rate, reports and waits out the profit unlock. Reopens
    /// the same book under the next round number if the warp passed the deadline.
    function _raisePps(uint256 bps) internal {
        waUSDC.simulateYield(bps);
        vm.prank(keeper);
        strategy.report();
        vm.warp(block.timestamp + 10 days + 1);
        vm.roll(block.number + 1);
        (bytes32 root, uint64 deadline,) = auction.rounds(round);
        if (root != bytes32(0) && deadline < block.timestamp) {
            ++round;
            _open();
        }
    }
}
