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
import {IERC20Permit} from "../../../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

/// @dev Shared fixture: the auction behind a proxy, an origination account with MorphoCredit debt, the production
/// Helper registered on MorphoCredit, a settler holding the week's repayment cash, and helpers to sign bids and USD3
/// permits the way holders do off-chain.
abstract contract RedemptionAuctionFixture is Setup {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    IUSD3RedemptionAuction internal auction;
    IERC20 internal usd3;
    IMorpho internal morphoCredit;

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    address internal origination = makeAddr("origination");

    uint256 internal constant SHARES = 4_000_000e6;
    uint256 internal constant ORIGINATION_DEBT = 10_000_000e6;
    uint16 internal constant MAX_DISCOUNT = 1_000;

    uint64 internal round;

    function setUp() public virtual override {
        super.setUp();
        usd3 = IERC20(address(strategy));
        morphoCredit = USD3(address(strategy)).morphoCredit();

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(address(usd3), address(underlyingAsset));
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, origination, MAX_DISCOUNT));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));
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

    function _bid(address holder, uint256 shares, uint16 discountBps, uint256 nonce, address source)
        internal
        view
        returns (IUSD3RedemptionAuction.Bid memory)
    {
        return IUSD3RedemptionAuction.Bid({
            owner: holder, shares: shares, discountBps: discountBps, round: round, nonce: nonce, source: source
        });
    }

    function _signBid(uint256 key, IUSD3RedemptionAuction.Bid memory b) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, auction.hashBid(b));
        return abi.encodePacked(r, s, v);
    }

    /// @dev The holder's USD3 permit letting the auction take `value` shares, encoded as the fill's `auth`.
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

    /// @dev A wallet fill as the settler would submit it: the signed bid, its permit, and the shares allocated.
    function _walletFill(address holder, uint256 key, uint256 bidShares, uint16 discountBps, uint256 fillShares)
        internal
        view
        returns (IUSD3RedemptionAuction.Fill memory f)
    {
        f.bid = _bid(holder, bidShares, discountBps, 1, address(0));
        f.signature = _signBid(key, f.bid);
        f.auth = _signPermit(key, holder, bidShares);
        f.shares = fillShares;
    }

    function _sweep(IUSD3RedemptionAuction.Fill[] memory fills) internal returns (uint256 burned, uint256 paid) {
        vm.prank(settler);
        (burned, paid) = auction.sweep(round, keccak256("book"), fills);
    }

    function _one(IUSD3RedemptionAuction.Fill memory f)
        internal
        pure
        returns (IUSD3RedemptionAuction.Fill[] memory fills)
    {
        fills = new IUSD3RedemptionAuction.Fill[](1);
        fills[0] = f;
    }

    function _originationBorrowShares() internal view returns (uint256) {
        return morphoCredit.position(USD3(address(strategy)).marketId(), origination).borrowShares;
    }
}
