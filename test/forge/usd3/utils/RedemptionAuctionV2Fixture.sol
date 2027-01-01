// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {Setup} from "./Setup.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {USD3RedemptionAuctionV2} from "../../../../src/usd3/USD3RedemptionAuctionV2.sol";
import {USD3MorphoUnwinder} from "../../../../src/usd3/USD3MorphoUnwinder.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockMorphoBlue, MockUsd3NavOracle} from "../mocks/MockMorphoBlue.sol";
import {
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// @dev Shared fixture for `USD3RedemptionAuctionV2`: the auction behind a TransparentUpgradeableProxy, a Morpho
/// unwinder bound to it, a mock Morpho Blue USD3/USDC market for loopers (also the flash lender), an origination
/// borrower that leaves USD3 with a set amount of drawable cash, and helpers that build a round's allocation book and
/// its Merkle tree (OpenZeppelin StandardMerkleTree leaves, sorted-pair hashing) the way 3Jane does off-chain.
abstract contract RedemptionAuctionV2Fixture is Setup {
    struct Alloc {
        address holder;
        uint256 shares;
        uint16 discountBps;
        address source;
    }

    USD3RedemptionAuctionV2 internal auction;
    USD3RedemptionAuctionV2 internal auctionImpl;
    USD3MorphoUnwinder internal unwinder;
    IERC20 internal usd3;
    MockMorphoBlue internal morpho;
    IMorphoBlueMarket.MarketParams internal params;

    address internal admin = makeAddr("admin");
    address internal poster = makeAddr("rootPoster");
    address internal sealSafe = makeAddr("sealSafe");
    address internal origination = makeAddr("origination");
    /// @dev Reads USD3's withdraw limit with the fence skipped: the cash a bypassed owner can draw.
    address internal cashProbe = makeAddr("cashProbe");

    /// @dev The unwinder's price floor: below 1 - LLTV (8.5%).
    uint16 internal constant MAX_LOOPER_DISCOUNT_BPS = 800;
    uint256 internal constant ROUND_CAP = 20_000_000e6;
    uint256 internal constant FLASH_LIQUIDITY = 50_000_000e6;
    /// @dev USD3's `ringFencedLiquidity` storage slot.
    uint256 internal constant RING_FENCED_LIQUIDITY_SLOT = 65;

    uint64 internal round = 1;
    Alloc[] internal book;

    function setUp() public virtual override {
        super.setUp();
        usd3 = IERC20(address(strategy));

        morpho = new MockMorphoBlue();
        params = IMorphoBlueMarket.MarketParams({
            loanToken: address(underlyingAsset),
            collateralToken: address(usd3),
            oracle: address(new MockUsd3NavOracle(address(usd3))),
            irm: makeAddr("irm"),
            lltv: 0.915e18
        });
        auctionImpl = new USD3RedemptionAuctionV2(address(usd3), address(underlyingAsset), address(morpho));
        auction = USD3RedemptionAuctionV2(
            address(
                new TransparentUpgradeableProxy(
                    address(auctionImpl),
                    makeAddr("auctionProxyOwner"),
                    abi.encodeCall(USD3RedemptionAuctionV2.initialize, (admin, poster, sealSafe, ROUND_CAP))
                )
            )
        );
        unwinder = new USD3MorphoUnwinder(address(auction), address(morpho), params, MAX_LOOPER_DISCOUNT_BPS);
        vm.prank(admin);
        auction.setSource(address(unwinder), true);

        vm.startPrank(management);
        USD3(address(strategy)).setRingFenceBypass(address(auction), true);
        USD3(address(strategy)).setRingFenceBypass(cashProbe, true);
        vm.stopPrank();

        address lender = makeAddr("lender");
        deal(address(underlyingAsset), lender, FLASH_LIQUIDITY);
        vm.startPrank(lender);
        underlyingAsset.approve(address(morpho), type(uint256).max);
        morpho.supply(params, FLASH_LIQUIDITY, lender);
        vm.stopPrank();
    }

    function _fundHolder(address holder, uint256 assets) internal {
        deal(address(underlyingAsset), holder, assets);
        vm.startPrank(holder);
        underlyingAsset.approve(address(strategy), assets);
        strategy.deposit(assets, holder);
        usd3.approve(address(auction), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev Gives `looper` `collateral` USD3 posted on the mock market with `debt` USDC borrowed against it, and
    /// authorizes the unwinder.
    function _openLoop(address looper, uint256 collateral, uint256 debt) internal {
        _fundHolder(looper, collateral);
        vm.startPrank(looper);
        usd3.approve(address(morpho), collateral);
        morpho.supplyCollateral(params, collateral, looper);
        morpho.borrow(params, debt, looper, looper);
        morpho.setAuthorization(address(unwinder), true);
        vm.stopPrank();
    }

    /// @dev Lends USD3 out to the origination borrower until `cash` of drawable cash is left. Call after deposits.
    function _leaveDrawableCash(uint256 cash) internal {
        createMarketDebt(origination, _drawableCash() - cash);
    }

    /// @dev Writes the fence `excess` above USD3's drawable cash, as on mainnet in December 2026, so ordinary holders
    /// can withdraw nothing.
    function _fenceAboveCash(uint256 excess) internal {
        uint256 fence = _drawableCash() + excess;
        vm.store(address(strategy), bytes32(RING_FENCED_LIQUIDITY_SLOT), bytes32(fence));
        assertEq(USD3(address(strategy)).ringFencedLiquidity(), fence, "fence slot");
        assertEq(strategy.availableWithdrawLimit(makeAddr("holder")), 0, "holders are fenced out");
    }

    function _drawableCash() internal view returns (uint256) {
        return strategy.availableWithdrawLimit(cashProbe);
    }

    function _allocate(address holder, uint256 shares, uint16 discountBps, bool onMorpho) internal returns (uint256) {
        book.push(Alloc(holder, shares, discountBps, onMorpho ? address(unwinder) : address(0)));
        return book.length - 1;
    }

    /// @dev Opens the round for a day. Nothing is sent to the auction.
    function _open() internal {
        vm.prank(poster);
        auction.openRound(round, _root(), uint64(block.timestamp + 1 days));
    }

    /// @dev Claims allocation `i` in full from the source it was booked with.
    function _claim(uint256 i) internal returns (uint256) {
        return _claimPart(i, book[i].source, book[i].shares);
    }

    function _claimPart(uint256 i, address source, uint256 shares) internal returns (uint256) {
        Alloc memory a = book[i];
        bytes32[] memory proof = _proof(i);
        vm.prank(a.holder);
        return auction.claim(round, a.shares, a.discountBps, source, shares, proof);
    }

    function _leaf(uint256 i) internal view returns (bytes32) {
        Alloc memory a = book[i];
        return keccak256(
            bytes.concat(
                keccak256(abi.encode(block.chainid, address(auction), round, a.holder, a.shares, a.discountBps))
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

    function _auctionUsdc() internal view returns (uint256) {
        return underlyingAsset.balanceOf(address(auction));
    }
}
