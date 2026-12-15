// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {USD3MorphoLoopAdapter} from "../../../src/usd3/USD3MorphoLoopAdapter.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IUSD3MorphoLoopAdapter} from "../../../src/usd3/interfaces/IUSD3MorphoLoopAdapter.sol";
import {IMorphoBlueMarket} from "../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IOracle} from "../../../src/interfaces/IOracle.sol";
import {AUTHORIZATION_TYPEHASH} from "../../../src/libraries/ConstantsLib.sol";
import {MockMorphoBlue, MockUsd3NavOracle} from "./mocks/MockMorphoBlue.sol";

contract USD3MorphoLoopAdapterTest is RedemptionAuctionFixture {
    USD3MorphoLoopAdapter internal adapter;
    MockMorphoBlue internal morpho;
    IMorphoBlueMarket.MarketParams internal params;

    address internal looper;
    uint256 internal looperKey;
    address internal holder;
    uint256 internal holderKey;

    uint256 internal constant COLLATERAL = 1_000_000e6;
    uint256 internal constant DEBT = 900_000e6; // 90% LTV at NAV 1, under the 91.5% LLTV
    uint16 internal constant MAX_LOOP_DISCOUNT = 825; // 1 - 91.5% LLTV, less one 25 bps tick

    function setUp() public override {
        super.setUp();
        (looper, looperKey) = makeAddrAndKey("looper");
        (holder, holderKey) = makeAddrAndKey("holder");

        morpho = new MockMorphoBlue();
        params = IMorphoBlueMarket.MarketParams({
            loanToken: address(underlyingAsset),
            collateralToken: address(usd3),
            oracle: address(new MockUsd3NavOracle(address(usd3))),
            irm: makeAddr("irm"),
            lltv: 0.915e18
        });
        adapter = new USD3MorphoLoopAdapter(address(morpho), address(auction), params, MAX_LOOP_DISCOUNT);
        vm.prank(admin);
        auction.setSource(address(adapter), true);

        address lender = makeAddr("lender");
        deal(address(underlyingAsset), lender, 50_000_000e6);
        vm.startPrank(lender);
        underlyingAsset.approve(address(morpho), type(uint256).max);
        morpho.supply(params, 50_000_000e6, lender);
        vm.stopPrank();

        _fundHolder(makeAddr("vaultHolderA"), SHARES);
        _fundHolder(makeAddr("vaultHolderB"), SHARES);
        _fundHolder(makeAddr("vaultHolderC"), SHARES);
        _fundHolder(makeAddr("vaultHolderD"), SHARES);
        _openLoop(looper, COLLATERAL, DEBT);
        _openOriginationDebt();
    }

    /*//////////////////////////////////////////////////////////////
                                 FILLS
    //////////////////////////////////////////////////////////////*/

    function test_signedAuthorizationFullFill() public {
        assertFalse(morpho.isAuthorized(looper, address(adapter)), "nothing authorized on-chain before the sweep");
        uint256 proceeds = auction.quote(COLLATERAL, 200);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        (uint256 burned, uint256 paid) = _sweep(_one(_loopFill(COLLATERAL, 200, COLLATERAL, true)));

        assertEq(paid, proceeds);
        assertEq(burned, COLLATERAL);
        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.totalSupply(), supplyBefore - COLLATERAL, "collateral redeemed and burned");
        // The looper held the DEBT USDC they borrowed; the sale repaid DEBT and paid them proceeds - DEBT.
        assertEq(underlyingAsset.balanceOf(looper), proceeds, "looper ends with the full sale value");
        assertEq(settlerBefore - underlyingAsset.balanceOf(settler), strategy.previewRedeem(COLLATERAL));
        assertEq(underlyingAsset.balanceOf(address(adapter)), 0, "adapter holds nothing");
    }

    function test_partialFillRepaysProceedsAndKeepsPositionHealthy() public {
        uint256 proceeds = auction.quote(COLLATERAL / 2, 200);
        _sweep(_one(_loopFill(COLLATERAL, 200, COLLATERAL / 2, true)));

        assertApproxEqAbs(morpho.borrowAssets(params, looper), DEBT - proceeds, 2, "proceeds went to the debt");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertEq(collateral, COLLATERAL / 2);
        assertEq(underlyingAsset.balanceOf(looper), DEBT, "no USDC to the looper until the debt is clear");
        assertGe(collateral * 0.915e18 / 1e18, morpho.borrowAssets(params, looper), "still healthy");
    }

    function test_walletAndLooperInOneSweep() public {
        _fundHolder(holder, 1_000_000e6);
        IUSD3RedemptionAuction.Fill[] memory fills = new IUSD3RedemptionAuction.Fill[](2);
        fills[0] = _walletFill(holder, holderKey, 1_000_000e6, 300, 1_000_000e6);
        fills[1] = _loopFill(COLLATERAL, 100, COLLATERAL, true);
        uint256 supplyBefore = usd3.totalSupply();

        _sweep(fills);

        assertEq(underlyingAsset.balanceOf(holder), auction.quote(1_000_000e6, 300), "wallet seller paid");
        assertEq(morpho.borrowAssets(params, looper), 0, "looper unwound");
        assertEq(usd3.totalSupply(), supplyBefore - 2_000_000e6, "both redeemed");
    }

    function test_looperBidFillsAcrossSweeps() public {
        IUSD3RedemptionAuction.Fill memory f = _loopFill(COLLATERAL, 200, COLLATERAL / 2, true);
        _sweep(_one(f));
        // Second sweep resubmits the same signed authorization; it is already applied, so Morpho rejects it and the
        // adapter carries on with the authorization in place.
        vm.roll(block.number + 5);
        _sweep(_one(f));

        assertEq(morpho.borrowAssets(params, looper), 0, "debt repaid across two sweeps");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertEq(collateral, 0);
        assertEq(auction.filledShares(looper, 1), COLLATERAL);
    }

    function test_priorOnChainAuthorizationNeedsNoSignature() public {
        vm.prank(looper);
        morpho.setAuthorization(address(adapter), true);
        (uint256 burned,) = _sweep(_one(_loopFill(COLLATERAL, 200, COLLATERAL, false)));
        assertEq(burned, COLLATERAL);
    }

    /*//////////////////////////////////////////////////////////////
                                 GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_unauthorizedLooperRevertsTheSweep() public {
        IUSD3RedemptionAuction.Fill memory f = _loopFill(COLLATERAL, 200, COLLATERAL, false);
        vm.prank(settler);
        vm.expectRevert(MockMorphoBlue.Unauthorized.selector);
        auction.sweep(round, bytes32(0), _one(f));
    }

    function test_authorizationForAnotherAddressIsIgnored() public {
        IUSD3RedemptionAuction.Fill memory f = _loopFill(COLLATERAL, 200, COLLATERAL, false);
        f.auth = _signMorphoAuth(looperKey, looper, makeAddr("someoneElse"));
        vm.prank(settler);
        vm.expectRevert(MockMorphoBlue.Unauthorized.selector);
        auction.sweep(round, bytes32(0), _one(f));
        assertFalse(morpho.isAuthorized(looper, makeAddr("someoneElse")), "not submitted");
    }

    function test_unhealthyPositionRevertsTheSweep() public {
        // Oracle drops 5%: 1M * 0.95 * 91.5% = 869k < 900k debt.
        vm.mockCall(params.oracle, abi.encodeCall(IOracle.price, ()), abi.encode(uint256(0.95e36)));
        IUSD3RedemptionAuction.Fill memory f = _loopFill(COLLATERAL, 200, COLLATERAL / 10, true);
        vm.prank(settler);
        vm.expectRevert(MockMorphoBlue.Unhealthy.selector);
        auction.sweep(round, bytes32(0), _one(f));
    }

    function test_deliverOnlyFromAuctionAndNeverBelowFloor() public {
        vm.expectRevert(IUSD3MorphoLoopAdapter.NotAuction.selector);
        adapter.deliver(looper, COLLATERAL, type(uint256).max, "");

        uint256 floor = auction.quote(COLLATERAL, MAX_LOOP_DISCOUNT);
        vm.prank(address(auction));
        vm.expectRevert(IUSD3MorphoLoopAdapter.PriceBelowFloor.selector);
        adapter.deliver(looper, COLLATERAL, floor - 1, "");
    }

    function test_constructorRejectsBadConfig() public {
        vm.expectRevert(IUSD3MorphoLoopAdapter.InvalidDiscount.selector);
        new USD3MorphoLoopAdapter(address(morpho), address(auction), params, 850); // 8.5% + 91.5% = 100%

        IMorphoBlueMarket.MarketParams memory wrong = params;
        wrong.loanToken = makeAddr("usdt");
        vm.expectRevert(IUSD3MorphoLoopAdapter.InvalidMarket.selector);
        new USD3MorphoLoopAdapter(address(morpho), address(auction), wrong, MAX_LOOP_DISCOUNT);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _openLoop(address who, uint256 collateral, uint256 debt) internal {
        deal(address(underlyingAsset), who, collateral);
        vm.startPrank(who);
        underlyingAsset.approve(address(strategy), collateral);
        strategy.deposit(collateral, who);
        usd3.approve(address(morpho), collateral);
        morpho.supplyCollateral(params, collateral, who, "");
        morpho.borrow(params, debt, who, who);
        vm.stopPrank();
    }

    function _loopFill(uint256 bidShares, uint16 discountBps, uint256 fillShares, bool withAuth)
        internal
        view
        returns (IUSD3RedemptionAuction.Fill memory f)
    {
        f.bid = _bid(looper, bidShares, discountBps, 1, address(adapter));
        f.signature = _signBid(looperKey, f.bid);
        if (withAuth) f.auth = _signMorphoAuth(looperKey, looper, address(adapter));
        f.shares = fillShares;
    }

    function _signMorphoAuth(uint256 key, address authorizer, address authorized) internal view returns (bytes memory) {
        IMorphoBlueMarket.Authorization memory a = IMorphoBlueMarket.Authorization({
            authorizer: authorizer,
            authorized: authorized,
            isAuthorized: true,
            nonce: morpho.nonce(authorizer),
            deadline: block.timestamp + 7 days
        });
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", morpho.DOMAIN_SEPARATOR(), keccak256(abi.encode(AUTHORIZATION_TYPEHASH, a)))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(a, IMorphoBlueMarket.Signature({v: v, r: r, s: s}));
    }
}
