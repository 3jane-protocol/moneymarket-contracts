// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {USD3MorphoLoopAdapter} from "../../../../src/usd3/USD3MorphoLoopAdapter.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @dev Morpho Blue entrypoints the fork test uses to open a looped position.
interface IMorphoBlueLooper is IMorphoBlueMarket {
    function supply(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, bytes calldata data)
        external
        returns (uint256, uint256);
    function supplyCollateral(MarketParams calldata p, uint256 assets, address onBehalf, bytes calldata data) external;
    function borrow(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256);
    function setAuthorization(address authorized, bool newIsAuthorized) external;
}

/**
 * @title USD3RedemptionAuctionForkTest
 * @notice Settles a redemption round through the auction proxy against the live USD3 proxy, upgraded to the current
 * implementation, and mainnet USDC.
 */
contract USD3RedemptionAuctionForkTest is MainnetForkBase {
    IUSD3RedemptionAuction internal auction;
    IERC20 internal usd3 = IERC20(USD3_PROXY);

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal sink = makeAddr("sink");
    // Fresh labels rather than forge's default "alice"/"bob", whose keys are public and which carry EIP-7702
    // delegations on mainnet.
    address internal alice = makeAddr("usd3-redemption-fork-alice");
    address internal bob = makeAddr("usd3-redemption-fork-bob");

    uint256 internal constant HOLDING = 1_000_000e6;

    // Morpho Blue USD3/USDC market 0xe3df58f9d3011b7481ff36b939fa5f8da642f34ea5792d25d3958dbf1efa26d7.
    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant USD3_USDC_ORACLE = 0x68b4c2B2b2e245AB54a3bD55DfD5A9d84f029C06;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    bytes32 internal constant USD3_USDC_MARKET = 0xe3df58f9d3011b7481ff36b939fa5f8da642f34ea5792d25d3958dbf1efa26d7;

    USD3MorphoLoopAdapter internal adapter;
    address internal looper = makeAddr("usd3-redemption-fork-looper");

    function setUp() public override {
        super.setUp();
        if (!isForkTest) return;

        _upgradeUsd3ToCurrent();
        // Book any pending loss so settlement prices against recognised NAV.
        vm.prank(ITokenizedStrategy(USD3_PROXY).keeper());
        ITokenizedStrategy(USD3_PROXY).report();

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(USD3_PROXY, USDC);
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, sink, 25, 1_000, uint128(1_000e6)));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));

        dealUSDC(settler, 10_000_000e6);
        vm.prank(settler);
        usdc().approve(address(auction), type(uint256).max);

        adapter = new USD3MorphoLoopAdapter(MORPHO_BLUE, address(auction), _marketParams(), 825);
        vm.prank(admin);
        auction.setMorphoAdapter(address(adapter));
    }

    function test_fork_marketParamsMatchLiveMarket() public requiresFork {
        assertEq(adapter.marketId(), USD3_USDC_MARKET);
    }

    function test_fork_looperUnwindsThroughMorphoBlue() public requiresFork {
        IMorphoBlueLooper morpho = IMorphoBlueLooper(MORPHO_BLUE);
        IMorphoBlueMarket.MarketParams memory p = _marketParams();

        // Lender liquidity so the borrow below fits whatever utilization the market is at.
        address lender = makeAddr("usd3-redemption-fork-lender");
        dealUSDC(lender, 5_000_000e6);
        vm.startPrank(lender);
        usdc().approve(MORPHO_BLUE, type(uint256).max);
        morpho.supply(p, 5_000_000e6, 0, lender, "");
        vm.stopPrank();

        // Looper at 90% LTV against the 91.5% LLTV.
        deal(USD3_PROXY, looper, HOLDING);
        uint256 debt = auction.quote(HOLDING, 0) * 90 / 100;
        vm.startPrank(looper);
        usd3.approve(MORPHO_BLUE, HOLDING);
        morpho.supplyCollateral(p, HOLDING, looper, "");
        morpho.borrow(p, debt, 0, looper, looper);
        morpho.setAuthorization(address(adapter), true);
        auction.placeMorphoBid(HOLDING, 200);
        vm.stopPrank();

        address[] memory book = new address[](1);
        book[0] = looper;
        uint256 proceeds = auction.quote(HOLDING, 200);
        vm.prank(settler);
        (, uint256 bought) = auction.settle(book, 10_000_000e6);

        (, uint128 borrowShares, uint128 collateral) = morpho.position(USD3_USDC_MARKET, looper);
        assertEq(borrowShares, 0, "debt repaid");
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(bought, HOLDING);
        assertEq(usd3.balanceOf(sink), HOLDING, "collateral delivered to sink");
        assertApproxEqAbs(usdc().balanceOf(looper), proceeds, 2, "looper holds the full sale value");
    }

    function test_fork_settlesRoundAgainstLiveUsd3() public requiresFork {
        _fundAndBid(alice, 200);
        _fundAndBid(bob, 100);

        // Alice's 2% level fits in full; half of Bob's 1% level fits.
        uint256 aliceQuote = auction.quote(HOLDING, 200);
        uint256 cap = aliceQuote + auction.quote(HOLDING / 2, 100);

        address[] memory book = new address[](2);
        (book[0], book[1]) = (alice, bob);
        vm.prank(settler);
        (uint256 spent, uint256 bought) = auction.settle(book, cap);

        assertLe(spent, cap);
        assertEq(usdc().balanceOf(alice), aliceQuote, "alice paid her full bid");
        assertEq(usd3.balanceOf(alice), 0, "alice delivered her full bid");
        assertApproxEqAbs(usd3.balanceOf(bob), HOLDING / 2, 2, "bob kept the unfilled half");
        assertApproxEqAbs(auction.bidOf(bob).shares, HOLDING / 2, 2, "bob's remainder stays bid");
        assertEq(usd3.balanceOf(sink), bought, "bought USD3 delivered to the sink");
    }

    function _marketParams() internal pure returns (IMorphoBlueMarket.MarketParams memory) {
        return IMorphoBlueMarket.MarketParams({
            loanToken: USDC,
            collateralToken: USD3_PROXY,
            oracle: USD3_USDC_ORACLE,
            irm: ADAPTIVE_CURVE_IRM,
            lltv: 0.915e18
        });
    }

    function _fundAndBid(address holder, uint16 discountBps) internal {
        deal(USD3_PROXY, holder, HOLDING);
        vm.startPrank(holder);
        usd3.approve(address(auction), HOLDING);
        auction.placeBid(HOLDING, discountBps);
        vm.stopPrank();
    }

    function _upgradeUsd3ToCurrent() internal {
        USD3 newImplementation = new USD3();
        address proxyAdmin = address(uint160(uint256(vm.load(USD3_PROXY, ERC1967Utils.ADMIN_SLOT))));
        address owner = ProxyAdmin(proxyAdmin).owner();
        vm.prank(owner);
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(USD3_PROXY), address(newImplementation), "");
    }
}
