// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {MockMorphoBlue} from "./mocks/MockMorphoBlue.sol";
import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {USD3} from "../../../src/usd3/USD3.sol";
import {Helper} from "../../../src/Helper.sol";
import {MorphoCredit} from "../../../src/MorphoCredit.sol";
import {MarketParams, Id} from "../../../src/interfaces/IMorpho.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IMorphoBlueMarket} from "../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {USD3MorphoUnwinder} from "../../../src/usd3/USD3MorphoUnwinder.sol";
import {IUSD3MorphoUnwinder} from "../../../src/usd3/interfaces/IUSD3MorphoUnwinder.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Initializable} from "../../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ERC1967Utils} from "../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

contract USD3RedemptionAuctionTest is RedemptionAuctionFixture {
    address internal alice = makeAddr("redemption-alice");
    address internal bob = makeAddr("redemption-bob");
    address internal looper = makeAddr("redemption-looper");

    uint256 internal constant COLLATERAL = 1_000_000e6;
    uint256 internal constant DEBT = 900_000e6; // 90% LTV at NAV 1, under the 91.5% LLTV

    function setUp() public override {
        super.setUp();
        _fundHolder(alice, SHARES);
        _fundHolder(bob, SHARES);
        _fundHolder(makeAddr("vaultHolderA"), SHARES);
        _fundHolder(makeAddr("vaultHolderB"), SHARES);
        _openLoop(looper, COLLATERAL, DEBT);
        _openOriginationDebt();
        vm.prank(alice);
        usd3.approve(address(auction), type(uint256).max);
        vm.prank(bob);
        usd3.approve(address(auction), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                               WALLET CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_walletClaimRepaysRedeemsAndDonatesSpread() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 500_000e6, 100, false);
        _open();

        uint256 payout = auction.quote(1_000_000e6, 200);
        uint256 repaid = strategy.previewRedeem(1_000_000e6);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 debtBefore = _originationBorrowShares();
        uint256 cashBefore = _cash();
        uint256 ppsBefore = strategy.convertToAssets(1e6);

        assertEq(_claim(a), payout);

        assertEq(usd3.balanceOf(alice), SHARES - 1_000_000e6, "shares taken");
        assertEq(usd3.totalSupply(), supplyBefore - 1_000_000e6, "shares burned");
        assertEq(underlyingAsset.balanceOf(alice), payout, "paid NAV less discount");
        assertLt(_originationBorrowShares(), debtBefore, "origination debt repaid");
        assertEq(
            cashBefore - _cash() + auction.accruedSpread(),
            repaid + auction.REPAY_MARGIN(),
            "auction spent the NAV plus the repay margin"
        );
        assertEq(auction.accruedSpread(), repaid - payout, "spread accrued");
        assertEq(auction.sweepSpread(), repaid - payout);
        assertEq(auction.accruedSpread(), 0);
        assertApproxEqAbs(strategy.nav() - strategy.totalAssets(), repaid - payout, 2, "spread swept to USD3");
        assertTrue(auction.claimed(_leaf(a)));

        vm.prank(management);
        strategy.setProfitMaxUnlockTime(0);
        vm.prank(keeper);
        strategy.report();
        assertGt(strategy.convertToAssets(1e6), ppsBefore, "redeeming below NAV is accretive");
    }

    /*//////////////////////////////////////////////////////////////
                               LOOPER CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_looperFullUnwind() public {
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);

        uint256 payout = auction.quote(COLLATERAL, 200);
        uint256 repaid = strategy.previewRedeem(COLLATERAL);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 cashBefore = _cash();

        assertEq(_claim(l), payout);

        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        (,, uint128 collateral) = morpho.position(unwinder.marketId(), looper);
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.totalSupply(), supplyBefore - COLLATERAL, "collateral redeemed and burned");
        // The looper still holds the DEBT they borrowed; the claim repaid DEBT and sent them payout - DEBT.
        assertEq(underlyingAsset.balanceOf(looper), payout, "looper ends with the full sale value");
        assertEq(
            cashBefore - _cash() + auction.accruedSpread(), repaid + auction.REPAY_MARGIN(), "fronted payout came back"
        );
    }

    function test_looperPartialClaimStaysHealthy() public {
        uint256 l = _allocate(looper, COLLATERAL / 2, 200, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);
        uint256 payout = auction.quote(COLLATERAL / 2, 200);
        uint256 repaid = strategy.previewRedeem(COLLATERAL / 2);
        uint256 cashBefore = _cash();

        _claim(l);

        assertApproxEqAbs(morpho.borrowAssets(params, looper), DEBT - payout, 2, "payout went to the debt");
        (,, uint128 collateral) = morpho.position(unwinder.marketId(), looper);
        assertEq(collateral, COLLATERAL / 2);
        assertEq(underlyingAsset.balanceOf(looper), DEBT, "nothing paid out while debt remains");
        assertGe(uint256(collateral) * 0.915e18 / 1e18, morpho.borrowAssets(params, looper), "still healthy");
        assertEq(cashBefore - _cash() + auction.accruedSpread(), repaid + auction.REPAY_MARGIN());
    }

    function test_unauthorizedLooperReverts() public {
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        _open();
        vm.expectRevert(MockMorphoBlue.Unauthorized.selector);
        _claim(l);
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_rejectsClaimsOutsideTheRoot() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _allocate(bob, 500_000e6, 100, false);
        _open();
        bytes32[] memory proof = _proof(a);

        // Not the caller's allocation.
        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 200, address(0), proof);

        vm.startPrank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 100, address(0), proof);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(round, 2_000_000e6, 200, address(0), proof);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 200, address(unwinder), proof);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        auction.claim(round, 1_000_000e6, 200, address(0), new bytes32[](1));
        vm.stopPrank();
    }

    function test_claimsOnce() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _fund(strategy.previewRedeem(1_000_000e6) + auction.REPAY_MARGIN()); // cash for the second attempt
        _open();
        _claim(a);
        vm.expectRevert(IUSD3RedemptionAuction.AlreadyClaimed.selector);
        _claim(a);
    }

    function test_zeroDiscountWalletClaimPaysTheFullNav() public {
        uint256 a = _allocate(alice, 1_000_000e6, 0, false);
        _open();

        uint256 nav = strategy.previewRedeem(1_000_000e6);
        uint256 cashBefore = _cash();

        assertEq(_claim(a), nav);

        assertEq(underlyingAsset.balanceOf(alice), nav, "paid the full NAV");
        assertEq(auction.accruedSpread(), 0, "no spread");
        assertEq(cashBefore - _cash(), nav + auction.REPAY_MARGIN(), "auction spent the NAV plus the repay margin");
    }

    function test_zeroDiscountLooperClaimPaysTheFullNav() public {
        uint256 l = _allocate(looper, COLLATERAL, 0, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);

        uint256 nav = strategy.previewRedeem(COLLATERAL);

        assertEq(_claim(l), nav);

        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        assertEq(underlyingAsset.balanceOf(looper), nav, "looper ends with the full NAV");
        assertEq(auction.accruedSpread(), 0, "no spread");
    }

    function test_rejectsAfterDeadline() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();
        (, uint64 deadline) = auction.rounds(round);
        vm.warp(deadline + 1);
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        _claim(a);
    }

    function test_rejectsUnopenedRound() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _fund(_fundingForBook());
        vm.expectRevert(IUSD3RedemptionAuction.ClaimPeriodOver.selector);
        _claim(a);
    }

    function test_rejectsWhileLossIsPending() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();
        vm.mockCall(address(strategy), abi.encodeWithSignature("nav()"), abi.encode(uint256(0)));
        vm.expectRevert(IUSD3RedemptionAuction.PendingLoss.selector);
        _claim(a);
    }

    function test_walletClaimNeedsTheNav() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp + 1 days));
        _fund(strategy.previewRedeem(1_000_000e6) + auction.REPAY_MARGIN() - 1);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunds.selector);
        _claim(a);
        _fund(1);
        _claim(a);
    }

    function test_looperClaimNeedsTheNavPlusPayout() public {
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp + 1 days));
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);
        _fund(_fundingForBook() - 1);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunds.selector);
        _claim(l);
        _fund(1);
        _claim(l);
    }

    /*//////////////////////////////////////////////////////////////
                                  OWNER
    //////////////////////////////////////////////////////////////*/

    function test_openRoundIsRootPosterOnlyAndOnce() public {
        _allocate(alice, 1_000_000e6, 200, false);
        bytes32 root = _root();
        uint64 deadline = uint64(block.timestamp + 1 days);

        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotRootPoster.selector);
        auction.openRound(round, root, deadline);
        // The owner holds the fund-moving powers but cannot post roots.
        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.NotRootPoster.selector);
        auction.openRound(round, root, deadline);

        vm.startPrank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidRound.selector);
        auction.openRound(round, bytes32(0), deadline);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidRound.selector);
        auction.openRound(round, root, uint64(block.timestamp - 1));

        vm.expectEmit(address(auction));
        emit IUSD3RedemptionAuction.RoundOpened(round, root, deadline);
        auction.openRound(round, root, deadline);
        vm.expectRevert(IUSD3RedemptionAuction.RoundAlreadyOpened.selector);
        auction.openRound(round, root, deadline);
        vm.stopPrank();

        (bytes32 storedRoot, uint64 storedDeadline) = auction.rounds(round);
        assertEq(storedRoot, root);
        assertEq(storedDeadline, deadline);
    }

    function test_sweepSendsAccruedSpreadToRecipient() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();
        _claim(a);
        uint256 spread = auction.accruedSpread();
        assertGt(spread, 0);

        address treasury = makeAddr("treasury");
        vm.prank(admin);
        auction.setSpreadRecipient(treasury);
        vm.prank(bob);
        assertEq(auction.sweepSpread(), spread, "anyone can sweep");
        assertEq(underlyingAsset.balanceOf(treasury), spread);
        assertEq(auction.accruedSpread(), 0);
        assertEq(auction.sweepSpread(), 0, "nothing left to sweep");
    }

    function test_accruedSpreadNeverFundsClaimsOrWithdrawals() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        uint256 b = _allocate(bob, 1_000_000e6, 200, false);
        _fund(strategy.previewRedeem(1_000_000e6) + auction.REPAY_MARGIN());
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp + 1 days));
        _claim(a);
        uint256 spread = auction.accruedSpread();
        assertEq(_cash(), spread, "only the accrued spread is left");

        // Bob's claim would need cash; the accrued spread is not available to it.
        bytes32[] memory proof = _proof(b);
        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunds.selector);
        auction.claim(round, 1_000_000e6, 200, address(0), proof);

        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunds.selector);
        auction.withdraw(address(underlyingAsset), admin, 1);
    }

    function test_operatorWithdrawsIdleToTheRecipientOnly() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();
        _fund(5_000e6);
        _claim(a);
        uint256 spread = auction.accruedSpread();
        uint256 idle = _cash() - spread;

        address ops = makeAddr("ops-eoa");
        address treasury = makeAddr("idle-treasury");
        vm.startPrank(admin);
        auction.setOperator(ops);
        auction.setIdleRecipient(treasury);
        vm.stopPrank();

        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOperator.selector);
        auction.withdrawIdle(1);

        // Only idle funding, never the accrued spread.
        vm.prank(ops);
        vm.expectRevert(IUSD3RedemptionAuction.InsufficientFunds.selector);
        auction.withdrawIdle(idle + 1);

        vm.prank(ops);
        auction.withdrawIdle(idle);
        assertEq(underlyingAsset.balanceOf(treasury), idle, "idle funding to the owner-set recipient");
        assertEq(_cash(), spread, "accrued spread untouched");
        assertEq(auction.sweepSpread(), spread);
    }

    function test_withdrawIdleNeedsARecipientAndOwnerSetsRoles() public {
        address ops = makeAddr("ops-eoa");
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setOperator(ops);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setIdleRecipient(ops);

        vm.prank(admin);
        auction.setOperator(ops);
        assertEq(auction.operator(), ops);
        _fund(1_000e6);
        vm.prank(ops);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.withdrawIdle(1_000e6);

        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setIdleRecipient(address(0));

        // The operator cannot open rounds.
        vm.prank(ops);
        vm.expectRevert(IUSD3RedemptionAuction.NotRootPoster.selector);
        auction.openRound(round, bytes32(uint256(1)), uint64(block.timestamp + 1 days));
    }

    function test_ownerSetsTheRootPosterAndThePosterHasNoOtherPower() public {
        assertEq(auction.rootPoster(), poster);
        address multisig = makeAddr("multisig");
        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setRootPoster(multisig);

        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.withdraw(address(underlyingAsset), poster, 0);
        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(poster, true);
        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.NotOperator.selector);
        auction.withdrawIdle(0);

        vm.expectEmit(address(auction));
        emit IUSD3RedemptionAuction.RootPosterSet(multisig);
        vm.prank(admin);
        auction.setRootPoster(multisig);
        assertEq(auction.rootPoster(), multisig);

        vm.prank(poster);
        vm.expectRevert(IUSD3RedemptionAuction.NotRootPoster.selector);
        auction.openRound(round, bytes32(uint256(1)), uint64(block.timestamp + 1 days));
        vm.prank(multisig);
        auction.openRound(round, bytes32(uint256(1)), uint64(block.timestamp + 1 days));
    }

    function test_setSpreadRecipientIsOwnerOnly() public {
        assertEq(auction.spreadRecipient(), address(usd3), "defaults to USD3");
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSpreadRecipient(alice);
        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setSpreadRecipient(address(0));
        vm.prank(admin);
        auction.setSpreadRecipient(alice);
        assertEq(auction.spreadRecipient(), alice);
    }

    function test_withdrawIsOwnerOnly() public {
        _fund(1_000e6);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.withdraw(address(underlyingAsset), alice, 1_000e6);

        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.withdraw(address(underlyingAsset), address(0), 1_000e6);

        vm.expectEmit(true, true, false, true, address(auction));
        emit IUSD3RedemptionAuction.Withdrawn(address(underlyingAsset), admin, 1_000e6);
        vm.prank(admin);
        auction.withdraw(address(underlyingAsset), admin, 1_000e6);
        assertEq(underlyingAsset.balanceOf(admin), 1_000e6);
        assertEq(_cash(), 0);
    }

    /// @dev A leaf commits to the chain and the auction, so a proof for one auction cannot be used on another.
    function test_leafIsBoundToChainAndAuction() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        bytes32 here = auction.leaf(round, alice, 1_000_000e6, 200, address(0));
        assertEq(here, _leaf(a), "leaf matches the off-chain encoding");

        USD3RedemptionAuction other = USD3RedemptionAuction(
            address(
                new TransparentUpgradeableProxy(
                    address(auctionImpl),
                    auctionProxyOwner,
                    abi.encodeCall(USD3RedemptionAuction.initialize, (admin, origination, poster))
                )
            )
        );
        assertTrue(other.leaf(round, alice, 1_000_000e6, 200, address(0)) != here, "other auction, other leaf");

        vm.chainId(block.chainid + 1);
        assertTrue(auction.leaf(round, alice, 1_000_000e6, 200, address(0)) != here, "other chain, other leaf");
        vm.chainId(block.chainid - 1);

        // This auction's root posted on the other auction does not verify there.
        _allocate(bob, 500_000e6, 100, false);
        bytes32 root = _root();
        vm.prank(poster);
        other.openRound(round, root, uint64(block.timestamp + 1 days));
        bytes32[] memory proof = _proof(a);
        vm.prank(alice);
        usd3.approve(address(other), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidProof.selector);
        other.claim(round, 1_000_000e6, 200, address(0), proof);
    }

    function test_unwinderRejectsOtherMarkets() public {
        IMorphoBlueMarket.MarketParams memory p = params;
        p.collateralToken = address(underlyingAsset);
        vm.expectRevert(IUSD3MorphoUnwinder.InvalidMarket.selector);
        new USD3MorphoUnwinder(address(auction), address(morpho), p, MAX_LOOPER_DISCOUNT_BPS);
    }

    function test_unwinderRejectsFloorAtOrBeyondOneMinusLltv() public {
        // LLTV is 91.5%, so the discount must stay below 8.5%.
        vm.expectRevert(IUSD3MorphoUnwinder.InvalidDiscount.selector);
        new USD3MorphoUnwinder(address(auction), address(morpho), params, 850);
        vm.expectRevert(IUSD3MorphoUnwinder.InvalidDiscount.selector);
        new USD3MorphoUnwinder(address(auction), address(morpho), params, 10_000);
        // A zero floor would reject every looper claim.
        vm.expectRevert(IUSD3MorphoUnwinder.InvalidDiscount.selector);
        new USD3MorphoUnwinder(address(auction), address(morpho), params, 0);

        USD3MorphoUnwinder u = new USD3MorphoUnwinder(address(auction), address(morpho), params, 849);
        assertEq(u.maxDiscountBps(), 849);
        assertEq(unwinder.maxDiscountBps(), MAX_LOOPER_DISCOUNT_BPS);
    }

    function test_deliverRejectsPayoutBelowFloor() public {
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);
        uint256 floor = strategy.convertToAssets(COLLATERAL) * (10_000 - MAX_LOOPER_DISCOUNT_BPS) / 10_000;
        deal(address(underlyingAsset), address(auction), floor);

        vm.startPrank(address(auction));
        underlyingAsset.approve(address(unwinder), floor);
        vm.expectRevert(IUSD3MorphoUnwinder.PriceBelowFloor.selector);
        unwinder.deliver(looper, COLLATERAL, floor - 1);
        vm.expectRevert(IUSD3MorphoUnwinder.PriceBelowFloor.selector);
        unwinder.deliver(looper, COLLATERAL, 0);

        unwinder.deliver(looper, COLLATERAL, floor);
        vm.stopPrank();
        assertEq(usd3.balanceOf(address(auction)), COLLATERAL, "collateral delivered at the floor");
        assertEq(morpho.borrowAssets(params, looper), 0, "debt repaid");
        assertEq(underlyingAsset.balanceOf(looper), floor, "looper holds the floor price");
    }

    function test_looperClaimBeyondFloorReverts() public {
        uint256 l = _allocate(looper, COLLATERAL, MAX_LOOPER_DISCOUNT_BPS + 1, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);
        vm.expectRevert(IUSD3MorphoUnwinder.PriceBelowFloor.selector);
        _claim(l);
    }

    function test_looperClaimAtFloor() public {
        uint256 l = _allocate(looper, COLLATERAL, MAX_LOOPER_DISCOUNT_BPS, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);
        assertEq(_claim(l), auction.quote(COLLATERAL, MAX_LOOPER_DISCOUNT_BPS));
        assertEq(morpho.borrowAssets(params, looper), 0);
    }

    function test_deliverIsAuctionOnly() public {
        vm.expectRevert(IUSD3MorphoUnwinder.NotAuction.selector);
        unwinder.deliver(looper, 1e6, 1e6);
    }

    function test_delistedSourceIsRejected() public {
        uint256 i = _allocate(looper, COLLATERAL, 200, true);
        _open();
        vm.prank(admin);
        auction.setSource(address(unwinder), false);
        bytes32[] memory proof = _proof(i);
        vm.prank(looper);
        vm.expectRevert(IUSD3RedemptionAuction.UnknownSource.selector);
        auction.claim(round, COLLATERAL, 200, address(unwinder), proof);
    }

    function test_sourceMustDeliverExactly() public {
        ShortSource short = new ShortSource(usd3);
        vm.prank(admin);
        auction.setSource(address(short), true);
        vm.prank(alice);
        usd3.transfer(address(short), 1_000_000e6);
        book.push(Alloc(bob, 1_000_000e6, 200, address(short)));
        _open();
        bytes32[] memory proof = _proof(0);
        vm.prank(bob);
        vm.expectRevert(IUSD3RedemptionAuction.ShortDelivery.selector);
        auction.claim(round, 1_000_000e6, 200, address(short), proof);
    }

    function test_setSourceIsOwnerOnly() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(address(1), true);
        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setSource(address(0), true);
    }

    function test_setBorrowerIsOwnerOnly() public {
        address next = makeAddr("nextBorrower");
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setBorrower(next);

        vm.startPrank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.setBorrower(address(0));
        vm.expectEmit(address(auction));
        emit IUSD3RedemptionAuction.BorrowerSet(next);
        auction.setBorrower(next);
        vm.stopPrank();
        assertEq(auction.borrower(), next);
    }

    function test_transferOwnershipIsOwnerOnly() public {
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.transferOwnership(alice);

        vm.startPrank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        auction.transferOwnership(address(0));
        vm.expectEmit(address(auction));
        emit IUSD3RedemptionAuction.OwnershipTransferred(admin, alice);
        auction.transferOwnership(alice);
        vm.expectRevert(IUSD3RedemptionAuction.NotOwner.selector);
        auction.setSource(address(1), true);
        vm.stopPrank();

        assertEq(auction.owner(), alice);
        vm.prank(alice);
        auction.setSource(address(1), true);
        assertTrue(auction.isSource(address(1)));
    }

    /*//////////////////////////////////////////////////////////////
                                  PROXY
    //////////////////////////////////////////////////////////////*/

    function test_initializesBehindProxy() public view {
        assertEq(auction.owner(), admin);
        assertEq(auction.borrower(), origination);
        assertEq(address(auction.usd3()), address(usd3));
        assertEq(address(auction.usdc()), address(underlyingAsset));
        assertTrue(auction.isSource(address(unwinder)));
        assertEq(
            address(uint160(uint256(vm.load(address(auction), ERC1967Utils.IMPLEMENTATION_SLOT)))), address(auctionImpl)
        );
        assertEq(auctionProxyAdmin.owner(), auctionProxyOwner);
    }

    function test_cannotReinitializeProxyOrInitializeImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        auction.initialize(alice, alice, alice);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        auctionImpl.initialize(alice, alice, alice);
        assertEq(auctionImpl.owner(), address(0));
    }

    function test_initializeRejectsZeroAddresses() public {
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new USD3RedemptionAuction(address(0), address(underlyingAsset));
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new USD3RedemptionAuction(address(usd3), address(0));

        // The proxy constructor bubbles the initializer's revert.
        bytes memory noOwner = abi.encodeCall(USD3RedemptionAuction.initialize, (address(0), origination, poster));
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new TransparentUpgradeableProxy(address(auctionImpl), auctionProxyOwner, noOwner);
        bytes memory noBorrower = abi.encodeCall(USD3RedemptionAuction.initialize, (admin, address(0), poster));
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new TransparentUpgradeableProxy(address(auctionImpl), auctionProxyOwner, noBorrower);
        bytes memory noPoster = abi.encodeCall(USD3RedemptionAuction.initialize, (admin, origination, address(0)));
        vm.expectRevert(IUSD3RedemptionAuction.ZeroAddress.selector);
        new TransparentUpgradeableProxy(address(auctionImpl), auctionProxyOwner, noPoster);
    }

    function test_stateLivesInTheErc7201Namespace() public {
        bytes32 base = keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(base, 0x00438b5b786fda69569a614a8f8f6caf36ce0e96315721b6a95f2a4a46a92b00);

        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();
        _claim(a);
        (bytes32 root, uint64 deadline) = auction.rounds(round);

        // Struct order: owner, borrower, spreadRecipient, accruedSpread, operator, idleRecipient, isSource, rounds,
        // claimed, rootPoster.
        assertEq(_word(uint256(base)), uint256(uint160(admin)), "owner");
        assertEq(_word(uint256(base) + 1), uint256(uint160(origination)), "borrower");
        assertEq(_word(uint256(base) + 2), uint256(uint160(address(usd3))), "spreadRecipient");
        assertEq(_word(uint256(base) + 3), auction.accruedSpread(), "accruedSpread");
        assertEq(_word(uint256(base) + 4), 0, "operator unset");
        assertEq(_word(uint256(base) + 5), 0, "idleRecipient unset");
        assertEq(_word(uint256(keccak256(abi.encode(address(unwinder), uint256(base) + 6)))), 1, "isSource");
        uint256 roundSlot = uint256(keccak256(abi.encode(round, uint256(base) + 7)));
        assertEq(bytes32(_word(roundSlot)), root, "round root");
        assertEq(_word(roundSlot + 1), deadline, "round deadline");
        assertEq(_word(uint256(keccak256(abi.encode(_leaf(a), uint256(base) + 8)))), 1, "claimed");
        assertEq(_word(uint256(base) + 9), uint256(uint160(poster)), "rootPoster");

        // Nothing in the sequential slots a non-namespaced layout would use.
        for (uint256 i; i < 5; ++i) {
            assertEq(_word(i), 0, "sequential slot");
        }
    }

    function test_upgradeKeepsState() public {
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        uint256 b = _allocate(bob, 500_000e6, 100, false);
        _open();
        _claim(a);
        (bytes32 root, uint64 deadline) = auction.rounds(round);

        USD3RedemptionAuctionV2Mock next = new USD3RedemptionAuctionV2Mock(address(usd3), address(underlyingAsset));
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(auction));

        vm.prank(admin);
        vm.expectRevert();
        auctionProxyAdmin.upgradeAndCall(proxy, address(next), "");

        vm.prank(auctionProxyOwner);
        auctionProxyAdmin.upgradeAndCall(proxy, address(next), "");

        assertEq(USD3RedemptionAuctionV2Mock(address(auction)).version(), 2);
        assertEq(auction.owner(), admin);
        assertEq(auction.borrower(), origination);
        assertTrue(auction.isSource(address(unwinder)));
        (bytes32 rootAfter, uint64 deadlineAfter) = auction.rounds(round);
        assertEq(rootAfter, root);
        assertEq(deadlineAfter, deadline);
        assertTrue(auction.claimed(_leaf(a)));
        assertFalse(auction.claimed(_leaf(b)));

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        auction.initialize(alice, alice, alice);
        _fund(strategy.previewRedeem(1_000_000e6) + auction.REPAY_MARGIN());
        vm.expectRevert(IUSD3RedemptionAuction.AlreadyClaimed.selector);
        _claim(a);
        // The open round is still claimable under the new implementation.
        assertEq(_claim(b), auction.quote(500_000e6, 100));
    }

    function _word(uint256 slot) internal view returns (uint256) {
        return uint256(vm.load(address(auction), bytes32(slot)));
    }

    /*//////////////////////////////////////////////////////////////
                               RING FENCE
    //////////////////////////////////////////////////////////////*/

    function test_claimRevertsWhileFenceExceedsCashWithoutBypass() public {
        _fenceAboveCash();
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();

        Alloc memory alloc = book[a];
        bytes32[] memory proof = _proof(a);
        vm.prank(alice);
        vm.expectRevert(bytes("ERC4626: redeem more than max"));
        auction.claim(round, alloc.shares, alloc.discountBps, alloc.source, proof);
    }

    /// @dev With the fence above drawable cash, a bypassed auction still fills wallet and looper claims, other holders
    /// stay fenced, and each claim repays at least the cash it redeems, so the cash the fence reserves is untouched.
    function test_bypassedAuctionClaimsWhileFenceExceedsCash() public {
        uint256 fence = _fenceAboveCash();
        _bypassAuction();
        uint256 w = _allocate(alice, 1_000_000e6, 200, false);
        uint256 l = _allocate(looper, COLLATERAL, 200, true);
        _open();
        vm.prank(looper);
        morpho.setAuthorization(address(unwinder), true);

        uint256 cashBefore = _drawableCash();
        assertLt(cashBefore, fence, "fence exceeds drawable cash");
        assertEq(strategy.availableWithdrawLimit(bob), 0, "holders are fenced out");

        assertEq(_claim(w), auction.quote(1_000_000e6, 200), "wallet claim filled");
        assertEq(_claim(l), auction.quote(COLLATERAL, 200), "looper claim filled");

        assertGe(_drawableCash(), cashBefore, "claims leave drawable cash no lower");
        assertLe(_drawableCash(), cashBefore + 2 * auction.REPAY_MARGIN(), "only the repay margins stay behind");
        assertEq(USD3(address(strategy)).ringFencedLiquidity(), fence, "fence unchanged");
        assertEq(strategy.availableWithdrawLimit(bob), 0, "holders are still fenced out");
    }

    /// @dev Revoking the bypass makes the fence apply to the auction again.
    function test_revokedBypassBlocksClaimsAgain() public {
        _fenceAboveCash();
        _bypassAuction();
        vm.prank(management);
        USD3(address(strategy)).setRingFenceBypass(address(auction), false);
        uint256 a = _allocate(alice, 1_000_000e6, 200, false);
        _open();

        Alloc memory alloc = book[a];
        bytes32[] memory proof = _proof(a);
        vm.prank(alice);
        vm.expectRevert(bytes("ERC4626: redeem more than max"));
        auction.claim(round, alloc.shares, alloc.discountBps, alloc.source, proof);
    }

    /// @dev Any bypassed claim, whatever its size, discount or source, changes USD3's drawable cash only by the repay
    /// margin it leaves behind.
    function testFuzz_bypassedClaimNeverSpendsFencedCash(uint256 shares, uint16 discountBps, bool onMorpho) public {
        discountBps = uint16(bound(discountBps, 0, onMorpho ? MAX_LOOPER_DISCOUNT_BPS : 5_000));
        shares = bound(shares, 1e6, onMorpho ? COLLATERAL : SHARES);
        _fenceAboveCash();
        _bypassAuction();
        address holder = onMorpho ? looper : alice;
        uint256 i = _allocate(holder, shares, discountBps, onMorpho);
        _open();
        if (onMorpho) {
            vm.prank(looper);
            morpho.setAuthorization(address(unwinder), true);
        }
        uint256 cashBefore = _drawableCash();

        _claim(i);

        assertGe(_drawableCash(), cashBefore, "claim never spends fenced cash");
        assertLe(_drawableCash(), cashBefore + auction.REPAY_MARGIN(), "claim leaves at most its repay margin");
    }

    /// @dev Mirrors mainnet: an LCC conduit's capital-call deposit raises the fence, then the facility borrows that
    /// cash, leaving the fence above what USD3 can draw. Returns the fence.
    function _fenceAboveCash() internal returns (uint256 fence) {
        address conduit = makeAddr("lcc-conduit");
        vm.prank(management);
        USD3(address(strategy)).setRingFenceConduit(conduit, true);
        _fundHolder(conduit, 3_000_000e6);
        fence = USD3(address(strategy)).ringFencedLiquidity();
        assertEq(fence, 3_000_000e6, "conduit deposit fenced");

        _draw(makeAddr("facility-draw"), _drawableCash() - 100_000e6);
        assertEq(_drawableCash(), 100_000e6, "drawable cash below the fence");
    }

    /// @dev Borrows `assets` from USD3's market within the current payment cycle.
    function _draw(address borrower, uint256 assets) internal {
        vm.prank(keeper);
        strategy.report();
        MarketParams memory mp = USD3(address(strategy)).marketParams();
        Id id = USD3(address(strategy)).marketId();
        vm.prank(mp.creditLine);
        MorphoCredit(address(morphoCredit)).setCreditLine(id, borrower, assets * 2, 0);
        Helper helper_ = Helper(MorphoCredit(address(morphoCredit)).helper());
        vm.prank(borrower);
        helper_.borrow(mp, assets);
    }

    function _bypassAuction() internal {
        vm.prank(management);
        USD3(address(strategy)).setRingFenceBypass(address(auction), true);
    }

    /// @dev USD3's drawable cash, read through a bypassed probe so the fence is not subtracted (floors are zero here).
    function _drawableCash() internal returns (uint256) {
        address probe = makeAddr("cash-probe");
        if (!USD3(address(strategy)).ringFenceBypass(probe)) {
            vm.prank(management);
            USD3(address(strategy)).setRingFenceBypass(probe, true);
        }
        return strategy.availableWithdrawLimit(probe);
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    /// @dev Every claim leaves the auction down exactly the NAV it repaid (net of the spread it accrues), the seller up
    /// exactly the payout, and USD3's NAV unchanged.
    function testFuzz_cashConservation(uint256 shares, uint16 discountBps, bool onMorpho) public {
        // Loopers stay within the unwinder's floor, which is below 1 - LLTV, so a partial sale from a 90% LTV
        // position remains healthy.
        discountBps = uint16(bound(discountBps, 0, onMorpho ? MAX_LOOPER_DISCOUNT_BPS : 5_000));
        shares = bound(shares, 1e6, onMorpho ? COLLATERAL : SHARES);
        address holder = onMorpho ? looper : alice;
        uint256 i = _allocate(holder, shares, discountBps, onMorpho);
        _open();
        if (onMorpho) {
            vm.prank(looper);
            morpho.setAuthorization(address(unwinder), true);
        }

        uint256 repaid = strategy.previewRedeem(shares);
        uint256 payout = auction.quote(shares, discountBps);
        uint256 cashBefore = _cash();
        uint256 holderValueBefore = underlyingAsset.balanceOf(holder) + morpho.borrowAssets(params, holder);
        uint256 navGapBefore = strategy.nav() - strategy.totalAssets();

        _claim(i);

        assertEq(
            cashBefore - _cash() + auction.accruedSpread(),
            repaid + auction.REPAY_MARGIN(),
            "auction spends the NAV plus the repay margin"
        );
        // A looper's payout lands as debt repaid plus USDC; a wallet's as USDC.
        uint256 debtAfter = morpho.borrowAssets(params, holder);
        uint256 holderGain = underlyingAsset.balanceOf(holder) + (onMorpho ? DEBT - debtAfter : 0)
            - (onMorpho ? DEBT : holderValueBefore);
        assertApproxEqAbs(holderGain, payout, 1, "seller receives the payout");
        assertEq(auction.accruedSpread(), repaid - payout, "spread accrued");
        assertApproxEqAbs(strategy.nav() - strategy.totalAssets(), navGapBefore, 2, "claim leaves USD3 NAV unchanged");
    }
}

/// @dev A later implementation with the same storage namespace, to check an upgrade keeps the proxy's state.
contract USD3RedemptionAuctionV2Mock is USD3RedemptionAuction {
    constructor(address usd3_, address usdc_) USD3RedemptionAuction(usd3_, usdc_) {}

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @dev A source that keeps the payout and delivers one share short, to check the auction's delivery check.
contract ShortSource {
    IERC20 internal immutable USD3;

    constructor(IERC20 usd3_) {
        USD3 = usd3_;
    }

    function deliver(address, uint256 shares, uint256) external {
        USD3.transfer(msg.sender, shares - 1);
    }
}
