// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {USD3RedemptionAuction, IPermit2} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";
import {
    ITransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

interface IPermit2Nonces {
    function invalidateUnorderedNonces(uint256 wordPos, uint256 mask) external;
}

/**
 * @title USD3RedemptionAuctionForkTest
 * @notice Settles redemption batches against the live USD3 proxy (upgraded to the current implementation) and the
 * deployed Uniswap Permit2, so bid signatures are checked by the real Permit2 rather than the unit-test mock.
 */
contract USD3RedemptionAuctionForkTest is MainnetForkBase {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    USD3RedemptionAuction internal auction;
    IERC20 internal usd3 = IERC20(USD3_PROXY);

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal sink = makeAddr("sink");
    address internal alice;
    uint256 internal aliceKey;
    address internal bob;
    uint256 internal bobKey;

    uint64 internal batch;
    uint256 internal constant HOLDING = 1_000_000e6;

    function setUp() public override {
        super.setUp();
        if (!isForkTest) return;

        _upgradeUsd3ToCurrent();
        // Book any pending loss so settlement prices against recognised NAV.
        vm.prank(ITokenizedStrategy(USD3_PROXY).keeper());
        ITokenizedStrategy(USD3_PROXY).report();

        auction = new USD3RedemptionAuction(usd3, usdc(), IPermit2(PERMIT2), 25, 1_000, sink, admin);
        bytes32 settlerRole = auction.SETTLER_ROLE();
        vm.prank(admin);
        auction.grantRole(settlerRole, settler);

        dealUSDC(settler, 10_000_000e6);
        vm.prank(settler);
        usdc().approve(address(auction), type(uint256).max);

        // Not forge's default "alice"/"bob": their keys are public, and on mainnet both carry EIP-7702 delegations, so
        // Permit2 checks them through ERC-1271 and their plain signatures are rejected.
        (alice, aliceKey) = makeAddrAndKey("usd3-redemption-fork-alice");
        (bob, bobKey) = makeAddrAndKey("usd3-redemption-fork-bob");
        _fundHolder(alice);
        _fundHolder(bob);

        batch = uint64(block.timestamp + 1 days);
    }

    function test_fork_settlesThroughDeployedPermit2() public requiresFork {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](2);
        bids[0] = _signed(alice, aliceKey, HOLDING, 200, 1);
        bids[1] = _signed(bob, bobKey, HOLDING, 100, 1);

        // Alice's 2% level fits in full; half of Bob's 1% level fits. Quote after the commit's warp, at settlement NAV.
        _commit();
        uint256 aliceQuote = auction.quote(HOLDING, 200);
        uint256 cap = aliceQuote + auction.quote(HOLDING / 2, 100);
        vm.prank(settler);
        (uint256 spent, uint256 bought) = auction.settle(batch, bids, cap);

        assertLe(spent, cap);
        assertEq(usdc().balanceOf(alice), aliceQuote, "alice paid her full bid");
        assertEq(usd3.balanceOf(alice), 0, "alice delivered her full bid");
        assertApproxEqAbs(usd3.balanceOf(bob), HOLDING / 2, 2, "bob kept the unfilled half");
        assertEq(usd3.balanceOf(sink), bought, "Permit2 delivered the bought USD3 to the sink");
        assertTrue(_nonceSpent(alice, 1) && _nonceSpent(bob, 1), "fills spend the Permit2 nonces");
    }

    function test_fork_bidCancelledInPermit2IsSkipped() public requiresFork {
        USD3RedemptionAuction.SignedBid[] memory bids = new USD3RedemptionAuction.SignedBid[](2);
        bids[0] = _signed(alice, aliceKey, HOLDING, 200, 1);
        bids[1] = _signed(bob, bobKey, HOLDING, 100, 1);
        vm.prank(alice);
        IPermit2Nonces(PERMIT2).invalidateUnorderedNonces(0, 1 << 1);

        _commit();
        vm.expectEmit(true, true, false, true, address(auction));
        emit USD3RedemptionAuction.BidSkipped(batch, alice, 1, USD3RedemptionAuction.SkipReason.NonceUsed);
        vm.prank(settler);
        auction.settle(batch, bids, 10_000_000e6);

        assertEq(usd3.balanceOf(alice), HOLDING, "cancelled bid untouched");
        assertEq(usdc().balanceOf(bob), auction.quote(HOLDING, 100), "next bid fills");
    }

    function _fundHolder(address holder) internal {
        deal(USD3_PROXY, holder, HOLDING);
        vm.prank(holder);
        usd3.approve(PERMIT2, type(uint256).max);
    }

    function _signed(address owner, uint256 key, uint256 shares, uint16 discountBps, uint256 nonce)
        internal
        view
        returns (USD3RedemptionAuction.SignedBid memory sb)
    {
        sb.bid = USD3RedemptionAuction.Bid({
            owner: owner,
            shares: shares,
            discountBps: discountBps,
            batch: batch,
            nonce: nonce,
            deadline: uint256(batch) + 7 days
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, auction.hashBid(sb.bid));
        sb.signature = abi.encodePacked(r, s, v);
    }

    function _commit() internal {
        vm.warp(batch);
        vm.prank(settler);
        auction.commitBook(batch, keccak256("book"));
    }

    function _nonceSpent(address owner, uint256 nonce) internal view returns (bool) {
        return (IPermit2(PERMIT2).nonceBitmap(owner, nonce >> 8) >> (nonce & 0xff)) & 1 == 1;
    }

    function _upgradeUsd3ToCurrent() internal {
        USD3 newImplementation = new USD3();
        address proxyAdmin = address(uint160(uint256(vm.load(USD3_PROXY, ERC1967Utils.ADMIN_SLOT))));
        address owner = ProxyAdmin(proxyAdmin).owner();
        vm.prank(owner);
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(USD3_PROXY), address(newImplementation), "");
    }
}
