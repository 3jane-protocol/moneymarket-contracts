// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./utils/Setup.sol";
import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {USD3MorphoLoopAdapter} from "../../../src/usd3/USD3MorphoLoopAdapter.sol";
import {IUSD3RedemptionAuction} from "../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IUSD3MorphoLoopAdapter} from "../../../src/usd3/interfaces/IUSD3MorphoLoopAdapter.sol";
import {IMorphoBlueMarket} from "../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IOracle} from "../../../src/interfaces/IOracle.sol";
import {MockMorphoBlue, MockUsd3NavOracle} from "./mocks/MockMorphoBlue.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    TransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

contract USD3MorphoLoopAdapterTest is Setup {
    IUSD3RedemptionAuction internal auction;
    USD3MorphoLoopAdapter internal adapter;
    MockMorphoBlue internal morpho;
    IMorphoBlueMarket.MarketParams internal params;
    IERC20 internal usd3;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal sink = makeAddr("sink");
    address internal looper = makeAddr("looper");
    address internal holder = makeAddr("holder");

    uint256 internal constant COLLATERAL = 1_000_000e6;
    uint256 internal constant DEBT = 900_000e6; // 90% LTV at NAV 1, under the 91.5% LLTV
    uint16 internal constant MAX_LOOP_DISCOUNT = 825; // 1 - 91.5% LLTV, less one 25 bps tick

    function setUp() public override {
        super.setUp();
        usd3 = IERC20(address(strategy));

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, sink, 25, 1_000, uint128(1_000e6)));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));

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

        // Lender liquidity for the looper to borrow.
        address lender = makeAddr("lender");
        deal(address(underlyingAsset), lender, 50_000_000e6);
        vm.startPrank(lender);
        underlyingAsset.approve(address(morpho), type(uint256).max);
        morpho.supply(params, 50_000_000e6, lender);
        vm.stopPrank();

        _openLoop(looper, COLLATERAL, DEBT);

        deal(address(underlyingAsset), settler, 100_000_000e6);
        vm.prank(settler);
        underlyingAsset.approve(address(auction), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                                 FILLS
    //////////////////////////////////////////////////////////////*/

    function test_fullFillRepaysDebtAndPaysTheRest() public {
        _morphoBid(looper, COLLATERAL, 200);
        uint256 proceeds = auction.quote(COLLATERAL, 200);

        (uint256 spent, uint256 bought) = _settle(10_000_000e6);

        assertEq(spent, proceeds);
        assertEq(bought, COLLATERAL);
        assertEq(morpho.borrowAssets(params, looper), 0, "debt fully repaid");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.balanceOf(sink), COLLATERAL, "collateral delivered to sink");
        // The looper held the DEBT USDC they borrowed; the sale repaid DEBT and paid them proceeds - DEBT.
        assertEq(underlyingAsset.balanceOf(looper), proceeds, "looper ends with the full sale value");
        assertEq(underlyingAsset.balanceOf(address(adapter)), 0, "adapter holds nothing");
        assertEq(auction.bidderCount(), 0);
    }

    function test_partialFillRepaysProceedsAndKeepsPositionHealthy() public {
        _morphoBid(looper, COLLATERAL, 200);
        uint256 cap = auction.quote(COLLATERAL / 2, 200);

        (, uint256 bought) = _settle(cap);

        assertApproxEqAbs(bought, COLLATERAL / 2, 1);
        assertApproxEqAbs(morpho.borrowAssets(params, looper), DEBT - cap, 2, "proceeds went to the debt");
        (,, uint128 collateral) = morpho.position(adapter.marketId(), looper);
        assertApproxEqAbs(collateral, COLLATERAL / 2, 1);
        assertEq(underlyingAsset.balanceOf(looper), DEBT, "no USDC to the looper until the debt is clear");
        assertApproxEqAbs(auction.bidOf(looper).shares, COLLATERAL / 2, 1, "remainder stays bid");
        // Still healthy: remaining collateral covers remaining debt at the LLTV.
        assertGe(collateral * 0.915e18 / 1e18, morpho.borrowAssets(params, looper));
    }

    function test_walletAndMorphoBidsSettleInOneBook() public {
        _fundWallet(holder, 1_000_000e6);
        vm.prank(holder);
        auction.placeBid(1_000_000e6, 300);
        _morphoBid(looper, COLLATERAL, 100);

        _settle(10_000_000e6);

        assertEq(underlyingAsset.balanceOf(holder), auction.quote(1_000_000e6, 300), "wallet seller paid");
        assertEq(morpho.borrowAssets(params, looper), 0, "looper unwound");
        assertEq(usd3.balanceOf(sink), 2_000_000e6);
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
        (, uint256 bought) = _settle(10_000_000e6);
        assertEq(bought, 0);
        assertEq(morpho.borrowAssets(params, looper), DEBT, "position untouched");
    }

    function test_unhealthyPositionIsSkipped() public {
        _morphoBid(looper, COLLATERAL, 200);
        // Oracle drops 5%: 1M * 0.95 * 91.5% = 869k < 900k debt.
        vm.mockCall(params.oracle, abi.encodeCall(IOracle.price, ()), abi.encode(uint256(0.95e36)));

        assertEq(adapter.deliverable(looper, COLLATERAL, 200), 0);
        (, uint256 bought) = _settle(10_000_000e6);
        assertEq(bought, 0, "left to Morpho liquidators");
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
        adapter.unwind(looper, COLLATERAL, type(uint256).max, sink);

        // Even the auction cannot pay less than NAV less the adapter's max discount.
        uint256 floor = auction.quote(COLLATERAL, MAX_LOOP_DISCOUNT);
        vm.prank(address(auction));
        vm.expectRevert(IUSD3MorphoLoopAdapter.PriceBelowFloor.selector);
        adapter.unwind(looper, COLLATERAL, floor - 1, sink);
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

    function _fundWallet(address who, uint256 assets) internal {
        deal(address(underlyingAsset), who, assets);
        vm.startPrank(who);
        underlyingAsset.approve(address(strategy), assets);
        strategy.deposit(assets, who);
        usd3.approve(address(auction), type(uint256).max);
        underlyingAsset.transfer(makeAddr("burn"), underlyingAsset.balanceOf(who));
        vm.stopPrank();
    }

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

    function _settle(uint256 cap) internal returns (uint256 spent, uint256 bought) {
        address[] memory list = auction.bidders();
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                if (_before(list[j], list[i])) (list[i], list[j]) = (list[j], list[i]);
            }
        }
        vm.prank(settler);
        (spent, bought) = auction.settle(list, cap);
    }

    function _before(address a, address b) internal view returns (bool) {
        uint16 da = auction.bidOf(a).discountBps;
        uint16 db = auction.bidOf(b).discountBps;
        return da > db || (da == db && a < b);
    }
}
