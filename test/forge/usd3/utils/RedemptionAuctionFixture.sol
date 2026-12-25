// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./Setup.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {Helper} from "../../../../src/Helper.sol";
import {MorphoCredit} from "../../../../src/MorphoCredit.sol";
import {IMorpho} from "../../../../src/interfaces/IMorpho.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {USD3MorphoUnwinder} from "../../../../src/usd3/USD3MorphoUnwinder.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockMorphoBlue, MockUsd3NavOracle} from "../mocks/MockMorphoBlue.sol";
import {
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @dev Shared fixture: the auction behind a TransparentUpgradeableProxy and its Morpho unwinder, an origination
/// account with MorphoCredit debt, the production Helper registered on MorphoCredit, a mock Morpho Blue USD3/USDC
/// market for loopers, and helpers that build a round's allocation book and its Merkle tree (OpenZeppelin
/// StandardMerkleTree leaves, sorted-pair hashing) the way 3Jane does off-chain.
abstract contract RedemptionAuctionFixture is Setup {
    struct Alloc {
        address holder;
        uint256 shares;
        uint16 discountBps;
        address source;
    }

    USD3RedemptionAuction internal auction;
    USD3RedemptionAuction internal auctionImpl;
    ProxyAdmin internal auctionProxyAdmin;
    USD3MorphoUnwinder internal unwinder;
    IERC20 internal usd3;
    IMorpho internal morphoCredit;
    MockMorphoBlue internal morpho;
    IMorphoBlueMarket.MarketParams internal params;

    address internal admin = makeAddr("admin");
    address internal origination = makeAddr("origination");
    address internal poster = makeAddr("rootPoster");
    address internal auctionProxyOwner = makeAddr("auctionProxyOwner");

    /// @dev The unwinder's price floor: below 1 - LLTV (8.5%).
    uint16 internal constant MAX_LOOPER_DISCOUNT_BPS = 800;

    uint256 internal constant SHARES = 4_000_000e6;
    uint256 internal constant ORIGINATION_DEBT = 10_000_000e6;

    uint64 internal round = 1;
    Alloc[] internal book;

    function setUp() public virtual override {
        super.setUp();
        usd3 = IERC20(address(strategy));
        morphoCredit = USD3(address(strategy)).morphoCredit();

        morpho = new MockMorphoBlue();
        params = IMorphoBlueMarket.MarketParams({
            loanToken: address(underlyingAsset),
            collateralToken: address(usd3),
            oracle: address(new MockUsd3NavOracle(address(usd3))),
            irm: makeAddr("irm"),
            lltv: 0.915e18
        });
        auctionImpl = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(auctionImpl),
            auctionProxyOwner,
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, origination, poster))
        );
        auction = USD3RedemptionAuction(address(proxy));
        auctionProxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(proxy), ERC1967Utils.ADMIN_SLOT)))));
        unwinder = new USD3MorphoUnwinder(address(auction), address(morpho), params, MAX_LOOPER_DISCOUNT_BPS);
        vm.prank(admin);
        auction.setSource(address(unwinder), true);

        address lender = makeAddr("lender");
        deal(address(underlyingAsset), lender, 50_000_000e6);
        vm.startPrank(lender);
        underlyingAsset.approve(address(morpho), type(uint256).max);
        morpho.supply(params, 50_000_000e6, lender);
        vm.stopPrank();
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
    }

    function _fundHolder(address holder, uint256 assets) internal {
        deal(address(underlyingAsset), holder, assets);
        vm.startPrank(holder);
        underlyingAsset.approve(address(strategy), assets);
        strategy.deposit(assets, holder);
        vm.stopPrank();
    }

    /// @dev Gives `looper` `collateral` USD3 posted on the mock market with `debt` USDC borrowed against it.
    function _openLoop(address looper, uint256 collateral, uint256 debt) internal {
        _fundHolder(looper, collateral);
        vm.startPrank(looper);
        usd3.approve(address(morpho), collateral);
        morpho.supplyCollateral(params, collateral, looper);
        morpho.borrow(params, debt, looper, looper);
        vm.stopPrank();
    }

    /// @dev Ops funds the auction with a plain USDC transfer.
    function _fund(uint256 amount) internal {
        address ops = makeAddr("ops");
        deal(address(underlyingAsset), ops, amount);
        vm.prank(ops);
        underlyingAsset.transfer(address(auction), amount);
    }

    /// @dev Adds an allocation; `onMorpho` routes it through the Morpho unwinder source.
    function _allocate(address holder, uint256 shares, uint16 discountBps, bool onMorpho) internal returns (uint256) {
        book.push(Alloc(holder, shares, discountBps, onMorpho ? address(unwinder) : address(0)));
        return book.length - 1;
    }

    /// @dev USDC the book needs: the NAV of every allocation plus every looper's payout, fronted until redemption.
    function _fundingForBook() internal view returns (uint256 funding) {
        for (uint256 i; i < book.length; ++i) {
            funding += strategy.previewRedeem(book[i].shares) + auction.REPAY_MARGIN();
            if (book[i].source != address(0)) funding += auction.quote(book[i].shares, book[i].discountBps);
        }
    }

    /// @dev Funds the book and opens the round for a day.
    function _open() internal {
        _fund(_fundingForBook());
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp + 1 days));
    }

    function _claim(uint256 i) internal returns (uint256) {
        Alloc memory a = book[i];
        bytes32[] memory proof = _proof(i);
        vm.prank(a.holder);
        return auction.claim(round, a.shares, a.discountBps, a.source, proof);
    }

    function _leaf(uint256 i) internal view returns (bytes32) {
        Alloc memory a = book[i];
        return keccak256(
            bytes.concat(
                keccak256(
                    abi.encode(block.chainid, address(auction), round, a.holder, a.shares, a.discountBps, a.source)
                )
            )
        );
    }

    function _layer0() internal view returns (bytes32[] memory layer) {
        layer = new bytes32[](book.length);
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

    function _cash() internal view returns (uint256) {
        return underlyingAsset.balanceOf(address(auction));
    }
}
