// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./Setup.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {Helper} from "../../../../src/Helper.sol";
import {MorphoCredit} from "../../../../src/MorphoCredit.sol";
import {IMorpho} from "../../../../src/interfaces/IMorpho.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {MockMorphoBlue} from "../mocks/MockMorphoBlue.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "../../../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// @dev Shared fixture: the auction behind a proxy and registered as USD3's redemption auction, a Morpho Blue mock to
/// flash-borrow from, an origination account with MorphoCredit debt, the production Helper registered on MorphoCredit,
/// a settler holding the week's repayment cash, and helpers that build a round's book and Merkle tree the way 3Jane
/// does off-chain.
abstract contract RedemptionAuctionFixture is Setup {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    IUSD3RedemptionAuction internal auction;
    IERC20 internal usd3;
    IMorpho internal morphoCredit;
    MockMorphoBlue internal morpho;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal origination = makeAddr("origination");

    uint256 internal constant SHARES = 4_000_000e6;
    uint256 internal constant ORIGINATION_DEBT = 10_000_000e6;
    uint16 internal constant MAX_DISCOUNT = 1_000;
    uint64 internal constant CLAIM_PERIOD = 1 days;

    uint64 internal round;

    function setUp() public virtual override {
        super.setUp();
        usd3 = IERC20(address(strategy));
        morphoCredit = USD3(address(strategy)).morphoCredit();

        morpho = new MockMorphoBlue();
        // Flash-loan liquidity for source claims.
        deal(address(underlyingAsset), address(morpho), 50_000_000e6);

        USD3RedemptionAuction implementation =
            new USD3RedemptionAuction(address(usd3), address(underlyingAsset), address(morpho));
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, origination, MAX_DISCOUNT, CLAIM_PERIOD));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));
        vm.prank(management);
        USD3(address(strategy)).setRedemptionAuction(address(auction));
        round = uint64(block.timestamp);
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
        // Leave the holder with no USDC so payouts are measured from zero.
        underlyingAsset.transfer(makeAddr("burn"), underlyingAsset.balanceOf(holder));
        vm.stopPrank();
    }

    /// @dev The holder's USD3 permit letting the auction take `value` shares, encoded as a claim's `auth`.
    function _signPermit(uint256 key, address holder, uint256 value) internal view returns (bytes memory) {
        uint256 deadline = block.timestamp + 7 days;
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_TYPEHASH, holder, address(auction), value, IERC20Permit(address(usd3)).nonces(holder), deadline
            )
        );
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", IERC20Permit(address(usd3)).DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(deadline, v, r, s);
    }

    /*//////////////////////////////////////////////////////////////
                    ROUND BOOK (what 3Jane builds off-chain)
    //////////////////////////////////////////////////////////////*/

    address[] internal allocOwners;
    IUSD3RedemptionAuction.Bid[] internal bids;
    bytes[] internal sigs;
    uint256[] internal allocated;

    /// @dev Signs a bid for the whole of `shares` and allocates all of it; returns its index in the book.
    function _allocate(address holder, uint256 key, uint256 shares, uint16 discountBps, address source)
        internal
        returns (uint256)
    {
        return _allocatePart(holder, key, shares, shares, discountBps, source);
    }

    /// @dev Signs a bid for `bidShares` and allocates `allocShares` of it; returns its index in the book.
    function _allocatePart(
        address holder,
        uint256 key,
        uint256 bidShares,
        uint256 allocShares,
        uint16 discountBps,
        address source
    ) internal returns (uint256) {
        IUSD3RedemptionAuction.Bid memory bid = IUSD3RedemptionAuction.Bid({
            shares: bidShares, discountBps: discountBps, round: round, source: source
        });
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(key, auction.hashBid(holder, bid));
        return _addLeaf(holder, bid, abi.encodePacked(r, s_, v), allocShares);
    }

    function _addLeaf(address holder, IUSD3RedemptionAuction.Bid memory bid, bytes memory sig, uint256 allocShares)
        internal
        returns (uint256)
    {
        allocOwners.push(holder);
        bids.push(bid);
        sigs.push(sig);
        allocated.push(allocShares);
        return bids.length - 1;
    }

    /// @dev The settler repays `reserve` into USD3's auction reserve, then opens the round with the book's root.
    function _open(uint256 reserve) internal {
        vm.startPrank(settler);
        if (reserve > 0) auction.fundReserve(reserve);
        auction.openRound(round, _root());
        vm.stopPrank();
    }

    /// @dev Reserve of the book's full NAV at current price. Each claim burns its discount shares and raises the price
    /// per share, so later claims pay more than they quote at open; sizing at NAV leaves headroom for that.
    function _fundingForBook() internal view returns (uint256 funding) {
        for (uint256 i; i < bids.length; ++i) {
            funding += auction.quote(allocated[i], 0);
        }
    }

    /// @dev The claim the book's `index` entry submits. Pure book data, so it can be built after `vm.prank`.
    function _c(uint256 index) internal view returns (IUSD3RedemptionAuction.Claim memory) {
        return IUSD3RedemptionAuction.Claim({
            bid: bids[index], signature: sigs[index], allocated: allocated[index], proof: _proof(index)
        });
    }

    /// @dev The book's `index` entry claims its whole allocation.
    function _claim(uint256 index, bytes memory auth) internal returns (uint256 payout) {
        IUSD3RedemptionAuction.Claim memory c = _c(index);
        vm.prank(allocOwners[index]);
        payout = auction.claim(c, auth);
    }

    function _leaf(uint256 i) internal view returns (bytes32) {
        return keccak256(
            bytes.concat(
                keccak256(abi.encode(bids[i].round, allocOwners[i], allocated[i], bids[i].discountBps, bids[i].source))
            )
        );
    }

    function _layer0() internal view returns (bytes32[] memory layer) {
        layer = new bytes32[](bids.length);
        for (uint256 i; i < layer.length; ++i) {
            layer[i] = _leaf(i);
        }
    }

    function _up(bytes32[] memory layer) internal pure returns (bytes32[] memory next) {
        next = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            if (2 * i + 1 == layer.length) {
                next[i] = layer[2 * i];
            } else {
                (bytes32 a, bytes32 b) = layer[2 * i] < layer[2 * i + 1]
                    ? (layer[2 * i], layer[2 * i + 1])
                    : (layer[2 * i + 1], layer[2 * i]);
                next[i] = keccak256(abi.encodePacked(a, b));
            }
        }
    }

    function _root() internal view returns (bytes32) {
        bytes32[] memory layer = _layer0();
        while (layer.length > 1) {
            layer = _up(layer);
        }
        return layer[0];
    }

    function _proof(uint256 index) internal view returns (bytes32[] memory proof) {
        bytes32[] memory layer = _layer0();
        bytes32[] memory buf = new bytes32[](32);
        uint256 n;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) buf[n++] = layer[sibling];
            layer = _up(layer);
            index /= 2;
        }
        proof = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            proof[i] = buf[i];
        }
    }

    function _originationBorrowShares() internal view returns (uint256) {
        return morphoCredit.position(USD3(address(strategy)).marketId(), origination).borrowShares;
    }
}
