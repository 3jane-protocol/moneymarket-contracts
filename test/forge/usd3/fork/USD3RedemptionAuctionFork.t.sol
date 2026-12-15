// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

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

        _fundAndBid(alice, 200);
        _fundAndBid(bob, 100);
    }

    function test_fork_settlesRoundAgainstLiveUsd3() public requiresFork {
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
