// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {RedemptionAuctionFixture} from "./utils/RedemptionAuctionFixture.sol";
import {USD3MorphoLoopAdapter} from "../../../src/usd3/USD3MorphoLoopAdapter.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IUSD3MorphoLoopAdapter} from "../../../src/usd3/interfaces/IUSD3MorphoLoopAdapter.sol";
import {IMorphoBlueMarket} from "../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IOracle} from "../../../src/interfaces/IOracle.sol";
import {MockMorphoBlue, MockUsd3NavOracle} from "./mocks/MockMorphoBlue.sol";

contract USD3MorphoLoopAdapterTest is RedemptionAuctionFixture {
    USD3MorphoLoopAdapter internal adapter;
    MockMorphoBlue internal morpho;
    IMorphoBlueMarket.MarketParams internal params;

    address internal looper = makeAddr("looper");
    address internal holder = makeAddr("holder");

    uint256 internal constant COLLATERAL = 1_000_000e6;
    uint256 internal constant DEBT = 900_000e6; // 90% LTV at NAV 1, under the 91.5% LLTV
    uint16 internal constant MAX_LOOP_DISCOUNT = 825; // 1 - 91.5% LLTV, less one 25 bps tick

    function setUp() public override {
        super.setUp();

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
        auction.setMorphoAdapter(address(adapter));

        // Lender liquidity for the looper to borrow on Morpho Blue.
        address lender = makeAddr("lender");
        deal(address(underlyingAsset), lender, 50_000_000e6);
        vm.startPrank(lender);
        underlyingAsset.approve(address(morpho), type(uint256).max);
        morpho.supply(params, 50_000_000e6, lender);
        vm.stopPrank();

        // Vault holders so USD3 can lend to the origination account.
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

    function test_fullFillRepaysDebtRedeemsCollateralAndPaysTheRest() public {
        _morphoBid(looper, COLLATERAL, 200);
        uint256 proceeds = auction.quote(COLLATERAL, 200);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 settlerBefore = underlyingAsset.balanceOf(settler);

        (uint256 burned, uint256 paid) = _settle(10_000_000e6);

        assertEq(paid, proceeds);
        assertEq(burned, COLLATERAL);
        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.totalSupply(), supplyBefore - COLLATERAL, "collateral redeemed and burned");
        // The looper held the DEBT USDC they borrowed; the sale repaid DEBT and paid them proceeds - DEBT.
        assertEq(underlyingAsset.balanceOf(looper), proceeds, "looper ends with the full sale value");
        assertEq(
            settlerBefore - underlyingAsset.balanceOf(settler),
            strategy.previewRedeem(COLLATERAL),
            "settler's net outlay is the repayment; the fronted payout came back"
        );
        assertEq(underlyingAsset.balanceOf(address(adapter)), 0, "adapter holds nothing");
        assertEq(underlyingAsset.balanceOf(address(auction)), 0, "auction holds nothing");
        assertEq(auction.bidderCount(), 0);
    }

    function test_partialFillRepaysProceedsAndKeepsPositionHealthy() public {
        _morphoBid(looper, COLLATERAL, 200);
        uint256 cap = strategy.convertToAssets(COLLATERAL / 2);
        uint256 proceeds = auction.quote(COLLATERAL / 2, 200);

        (uint256 burned,) = _settle(cap);

        assertApproxEqAbs(burned, COLLATERAL / 2, 1);
        assertApproxEqAbs(morpho.borrowAssets(params, looper), DEBT - proceeds, 2, "proceeds went to the debt");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertApproxEqAbs(collateral, COLLATERAL / 2, 1);
        assertEq(underlyingAsset.balanceOf(looper), DEBT, "no USDC to the looper until the debt is clear");
        assertApproxEqAbs(auction.bidOf(looper).shares, COLLATERAL / 2, 1, "remainder stays bid");
        assertGe(collateral * 0.915e18 / 1e18, morpho.borrowAssets(params, looper), "still healthy");
    }

    function test_walletAndMorphoBidsSettleInOneBook() public {
        _fundHolder(holder, 1_000_000e6);
        vm.prank(holder);
        auction.placeBid(1_000_000e6, 300);
        _morphoBid(looper, COLLATERAL, 100);
        uint256 supplyBefore = usd3.totalSupply();

        _settle(10_000_000e6);

        assertEq(underlyingAsset.balanceOf(holder), auction.quote(1_000_000e6, 300), "wallet seller paid");
        assertEq(morpho.borrowAssets(params, looper), 0, "looper unwound");
        assertEq(usd3.totalSupply(), supplyBefore - 2_000_000e6, "both redeemed");
    }

    /*//////////////////////////////////////////////////////////////
                          ELIGIBILITY AND GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_unauthorizedLooperIsRemoved() public {
        _morphoBid(looper, COLLATERAL, 200);
        vm.prank(looper);
        morpho.setAuthorization(address(adapter), false);

        vm.expectEmit(true, true, false, false, address(auction));
        emit IUSD3RedemptionAuction.BidRemoved(1, looper);
        (uint256 burned,) = _settle(10_000_000e6);
        assertEq(burned, 0);
        assertEq(morpho.borrowAssets(params, looper), DEBT, "position untouched");
    }

    function test_unhealthyPositionIsSkipped() public {
        _morphoBid(looper, COLLATERAL, 200);
        // Oracle drops 5%: 1M * 0.95 * 91.5% = 869k < 900k debt.
        vm.mockCall(params.oracle, abi.encodeCall(IOracle.price, ()), abi.encode(uint256(0.95e36)));

        assertEq(adapter.deliverable(looper, COLLATERAL, 200), 0);
        (uint256 burned,) = _settle(10_000_000e6);
        assertEq(burned, 0, "left to Morpho liquidators");
    }

    function test_morphoBidRespectsAdapterDiscountCap() public {
        vm.prank(looper);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidDiscount.selector);
        auction.placeMorphoBid(COLLATERAL, 850);

        vm.prank(admin);
        auction.setMorphoAdapter(address(0));
        vm.prank(looper);
        vm.expectRevert(IUSD3RedemptionAuction.MorphoBidsDisabled.selector);
        auction.placeMorphoBid(COLLATERAL, 200);
    }

    function test_unwindOnlyFromAuctionAndNeverBelowFloor() public {
        vm.expectRevert(IUSD3MorphoLoopAdapter.NotAuction.selector);
        adapter.unwind(looper, COLLATERAL, type(uint256).max, address(auction));

        // Even the auction cannot pay less than NAV less the adapter's max discount.
        uint256 floor = auction.quote(COLLATERAL, MAX_LOOP_DISCOUNT);
        vm.prank(address(auction));
        vm.expectRevert(IUSD3MorphoLoopAdapter.PriceBelowFloor.selector);
        adapter.unwind(looper, COLLATERAL, floor - 1, address(auction));
    }

    function test_adapterMustNameThisAuction() public {
        address stub = makeAddr("otherAuctionStub");
        vm.mockCall(stub, abi.encodeCall(IUSD3RedemptionAuction.usd3, ()), abi.encode(address(usd3)));
        vm.mockCall(stub, abi.encodeCall(IUSD3RedemptionAuction.usdc, ()), abi.encode(address(underlyingAsset)));
        USD3MorphoLoopAdapter other = new USD3MorphoLoopAdapter(address(morpho), stub, params, MAX_LOOP_DISCOUNT);
        vm.prank(admin);
        vm.expectRevert(IUSD3RedemptionAuction.InvalidAdapter.selector);
        auction.setMorphoAdapter(address(other));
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
        morpho.setAuthorization(address(adapter), true);
        vm.stopPrank();
    }

    function _morphoBid(address who, uint256 shares, uint16 discountBps) internal {
        vm.prank(who);
        auction.placeMorphoBid(shares, discountBps);
    }
}
