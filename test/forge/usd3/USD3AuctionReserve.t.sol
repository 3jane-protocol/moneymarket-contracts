// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./utils/Setup.sol";
import {RingFenceConduit} from "./USD3RingFence.t.sol";
import {USD3} from "../../../src/usd3/USD3.sol";
import {IERC20} from "../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";

/// @notice USD3's side of the redemption auction: the reserve only the auction may withdraw, and the auction-only
/// burn of its own shares. The auction is an ordinary account here; its contract is covered by its own suite.
contract USD3AuctionReserveTest is Setup {
    event RedemptionAuctionUpdated(address indexed auction);

    USD3 internal usd3;
    IERC20 internal shares;
    ITokenizedStrategy internal vault;

    address internal auction = makeAddr("auction");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant DEPOSIT = 1_000_000e6;
    uint256 internal constant RESERVE = 300_000e6;

    function setUp() public override {
        super.setUp();
        usd3 = USD3(address(strategy));
        shares = IERC20(address(strategy));
        vault = ITokenizedStrategy(address(strategy));

        _deposit(alice, DEPOSIT);
        _deposit(bob, DEPOSIT);
        _deposit(auction, DEPOSIT);

        vm.prank(management);
        usd3.setRedemptionAuction(auction);
    }

    /*//////////////////////////////////////////////////////////////
                              CONFIGURATION
    //////////////////////////////////////////////////////////////*/

    function test_setRedemptionAuctionIsManagementOnly() public {
        vm.prank(alice);
        vm.expectRevert();
        usd3.setRedemptionAuction(alice);

        vm.expectEmit(true, false, false, false, address(usd3));
        emit RedemptionAuctionUpdated(bob);
        vm.prank(management);
        usd3.setRedemptionAuction(bob);
        assertEq(usd3.redemptionAuction(), bob);
    }

    function test_auctionUpdateIsAuctionOnly() public {
        vm.prank(alice);
        vm.expectRevert(bytes("!auction"));
        usd3.auctionUpdate(RESERVE, 0);

        vm.prank(management);
        vm.expectRevert(bytes("!auction"));
        usd3.auctionUpdate(RESERVE, 0);

        vm.prank(alice);
        vm.expectRevert(bytes("!auction"));
        usd3.auctionUpdate(0, 1);

        vm.prank(auction);
        usd3.auctionUpdate(RESERVE, 0);
        assertEq(usd3.auctionReservedLiquidity(), RESERVE);

        // A replaced auction loses the right at once.
        vm.prank(management);
        usd3.setRedemptionAuction(bob);
        vm.prank(auction);
        vm.expectRevert(bytes("!auction"));
        usd3.auctionUpdate(0, 0);
        assertEq(usd3.auctionReservedLiquidity(), RESERVE, "reserve stays for the new auction");
    }

    /*//////////////////////////////////////////////////////////////
                              WITHDRAW LIMITS
    //////////////////////////////////////////////////////////////*/

    function test_otherHoldersCannotWithdrawIntoTheReserve() public {
        uint256 liquidity = usd3.availableWithdrawLimit(alice);
        assertEq(liquidity, 3 * DEPOSIT, "all deposits are liquid");
        uint256 reserve = DEPOSIT + RESERVE;

        vm.prank(auction);
        usd3.auctionUpdate(reserve, 0);
        assertEq(usd3.availableWithdrawLimit(alice), liquidity - reserve, "reserve excluded");
        assertEq(vault.maxWithdraw(alice), DEPOSIT, "alice still limited by her own balance");

        // Alice and Bob drain everything outside the reserve; the reserve is left for the auction.
        vm.prank(alice);
        vault.withdraw(DEPOSIT, alice, alice);
        uint256 bobMax = vault.maxWithdraw(bob);
        assertEq(bobMax, DEPOSIT - RESERVE, "bob stops at the reserve");
        vm.prank(bob);
        vm.expectRevert();
        vault.withdraw(bobMax + 1, bob, bob);
        vm.prank(bob);
        vault.withdraw(bobMax, bob, bob);
        assertEq(usd3.availableWithdrawLimit(bob), 0);
        assertEq(usd3.availableWithdrawLimit(auction), reserve, "reserve intact for the auction");
    }

    function test_auctionIsLimitedToTheReserve() public {
        assertEq(usd3.availableWithdrawLimit(auction), 0, "no reserve, nothing for the auction");

        vm.prank(auction);
        usd3.auctionUpdate(RESERVE, 0);
        assertEq(usd3.availableWithdrawLimit(auction), RESERVE);
        assertEq(vault.maxWithdraw(auction), RESERVE);

        vm.prank(auction);
        vm.expectRevert();
        vault.withdraw(RESERVE + 1, auction, auction);

        // A reserve above the cash on hand is capped by that cash.
        vm.prank(auction);
        usd3.auctionUpdate(10 * DEPOSIT, 0);
        assertEq(usd3.availableWithdrawLimit(auction), 3 * DEPOSIT);
        assertEq(usd3.availableWithdrawLimit(alice), 0);
    }

    function test_ringFenceStillAppliesToTheAuction() public {
        RingFenceConduit conduit = new RingFenceConduit(usd3);
        deal(address(underlyingAsset), address(conduit), DEPOSIT);
        vm.prank(management);
        usd3.setRingFenceConduit(address(conduit), true);
        conduit.depositSelf(DEPOSIT);
        assertEq(usd3.ringFencedLiquidity(), DEPOSIT);

        // 4M cash, 1M fenced: the auction reserve comes out of the 3M beyond the fence.
        vm.prank(auction);
        usd3.auctionUpdate(3 * DEPOSIT, 0);
        assertEq(usd3.availableWithdrawLimit(auction), 3 * DEPOSIT);
        assertEq(usd3.availableWithdrawLimit(alice), 0);

        // Fenced cash is never the auction's, however large the reserve.
        vm.prank(auction);
        usd3.auctionUpdate(4 * DEPOSIT, 0);
        assertEq(usd3.availableWithdrawLimit(auction), 3 * DEPOSIT, "fence applies before the reserve");
    }

    /*//////////////////////////////////////////////////////////////
                                  BURN
    //////////////////////////////////////////////////////////////*/

    function test_burnReducesSupplyWithNoAssetsOutAndRaisesPrice() public {
        uint256 supplyBefore = shares.totalSupply();
        uint256 totalAssetsBefore = vault.totalAssets();
        uint256 ppsBefore = vault.convertToAssets(1e6);
        uint256 cashBefore = usd3.availableWithdrawLimit(alice);
        uint256 burn = 100_000e6;

        vm.expectEmit(true, true, false, true, address(usd3));
        emit IERC20.Transfer(auction, address(0), burn);
        vm.prank(auction);
        usd3.auctionUpdate(0, burn);

        assertEq(shares.totalSupply(), supplyBefore - burn, "supply down");
        assertEq(shares.balanceOf(auction), DEPOSIT - burn, "burned from the auction");
        assertEq(vault.totalAssets(), totalAssetsBefore, "no assets out");
        assertEq(usd3.availableWithdrawLimit(alice), cashBefore, "no cash out");
        assertGt(vault.convertToAssets(1e6), ppsBefore, "price per share up at once");
        assertApproxEqAbs(vault.convertToAssets(shares.balanceOf(alice)), DEPOSIT * 30 / 29, 2, "holders gain pro rata");
    }

    function test_burnOnlyTouchesTheAuctionsOwnShares() public {
        uint256 aliceBefore = shares.balanceOf(alice);
        uint256 supplyBefore = shares.totalSupply();

        // Burning more than the auction holds burns only what it holds.
        vm.prank(auction);
        usd3.auctionUpdate(0, 2 * DEPOSIT);

        assertEq(shares.balanceOf(auction), 0);
        assertEq(shares.balanceOf(alice), aliceBefore, "other holders untouched");
        assertEq(shares.totalSupply(), supplyBefore - DEPOSIT);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _deposit(address who, uint256 assets) internal {
        deal(address(underlyingAsset), who, assets);
        vm.startPrank(who);
        underlyingAsset.approve(address(strategy), assets);
        vault.deposit(assets, who);
        vm.stopPrank();
    }
}
