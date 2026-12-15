// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./Setup.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {Helper} from "../../../../src/Helper.sol";
import {MorphoCredit} from "../../../../src/MorphoCredit.sol";
import {IMorpho} from "../../../../src/interfaces/IMorpho.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// @dev Shared fixture: four USD3 holders, an origination account with MorphoCredit debt, the production Helper
/// registered on MorphoCredit, and the auction behind a proxy with a settler holding the week's repayment cash.
abstract contract RedemptionAuctionFixture is Setup {
    IUSD3RedemptionAuction internal auction;
    IERC20 internal usd3;
    IMorpho internal morphoCredit;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal origination = makeAddr("origination");

    uint256 internal constant SHARES = 4_000_000e6;
    uint256 internal constant ORIGINATION_DEBT = 10_000_000e6;
    uint128 internal constant MIN_BID = 1_000e6;

    function setUp() public virtual override {
        super.setUp();
        usd3 = IERC20(address(strategy));
        morphoCredit = USD3(address(strategy)).morphoCredit();

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, origination, 25, 1_000, MIN_BID));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));
    }

    /// @dev Call after holders have deposited: lends part of the vault to the origination account, then swaps in the
    /// production Helper so repayments take the same path as on mainnet.
    function _openOriginationDebt() internal {
        createMarketDebt(origination, ORIGINATION_DEBT);
        Helper production = new Helper(
            address(morphoCredit), address(strategy), makeAddr("sUSD3"), address(underlyingAsset), address(waUSDC)
        );
        vm.prank(makeAddr("MorphoOwner"));
        MorphoCredit(address(morphoCredit)).setHelper(address(production));

        deal(address(underlyingAsset), settler, 100_000_000e6);
        vm.prank(settler);
        underlyingAsset.approve(address(auction), type(uint256).max);
    }

    function _fundHolder(address holder, uint256 assets) internal {
        deal(address(underlyingAsset), holder, assets);
        vm.startPrank(holder);
        underlyingAsset.approve(address(strategy), assets);
        strategy.deposit(assets, holder);
        usd3.approve(address(auction), type(uint256).max);
        // Leave the holder with no USDC so payouts are measured from zero.
        underlyingAsset.transfer(makeAddr("burn"), underlyingAsset.balanceOf(holder));
        vm.stopPrank();
    }

    function _bid(address holder, uint256 shares, uint16 discountBps) internal {
        vm.prank(holder);
        auction.placeBid(shares, discountBps, address(0));
    }

    function _originationBorrowShares() internal view returns (uint256) {
        return morphoCredit.position(USD3(address(strategy)).marketId(), origination).borrowShares;
    }

    /// @dev The book in settlement order: discount descending, then address ascending.
    function _sortedBook() internal view returns (address[] memory list) {
        list = auction.bidders();
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                if (_before(list[j], list[i])) (list[i], list[j]) = (list[j], list[i]);
            }
        }
    }

    function _before(address a, address b) internal view returns (bool) {
        uint16 da = auction.bidOf(a).discountBps;
        uint16 db = auction.bidOf(b).discountBps;
        return da > db || (da == db && a < b);
    }

    function _settle(uint256 cap) internal returns (uint256 burned, uint256 paid) {
        address[] memory list = _sortedBook();
        vm.prank(settler);
        (burned, paid) = auction.settle(list, cap);
    }
}
