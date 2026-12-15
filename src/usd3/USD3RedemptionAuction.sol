// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ECDSA} from "../../lib/openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "../../lib/openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IHelper} from "../interfaces/IHelper.sol";
import {IMorphoCredit} from "../interfaces/IMorpho.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3RedemptionAuction`.
/// @dev Deployed behind a TransparentUpgradeableProxy; all mutable state lives in the ERC-7201 namespace
/// `3jane.storage.USD3RedemptionAuction`. The EIP-712 domain is rebuilt for the proxy's address at call time.
///
/// `sweep` checks each fill against its signed bid, pulls the repayment (NAV of all shares redeemed) from the settler,
/// collects the shares, applies the repayment to the borrower's MorphoCredit debt through the protocol Helper and
/// redeems the shares from USD3 in the same transaction, so the cash the repayment adds is consumed before anyone else
/// can withdraw it. Sellers get NAV less their discount; the difference goes to USD3 rather than to the debt, which
/// would hand it to the borrower.
contract USD3RedemptionAuction is IUSD3RedemptionAuction, Initializable, EIP712 {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    bytes32 public constant BID_TYPEHASH =
        keccak256("Bid(address owner,uint256 shares,uint16 discountBps,uint64 round,uint256 nonce,address source)");

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuction
    struct AuctionStorage {
        address owner;
        address settler;
        address borrower;
        uint16 maxDiscountBps;
        mapping(address owner => mapping(uint256 nonce => bool)) nonceUsed;
        mapping(address source => bool) isSource;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1)) &
    /// ~bytes32(uint256(0xff))
    bytes32 internal constant AUCTION_STORAGE_LOCATION =
        0x00438b5b786fda69569a614a8f8f6caf36ce0e96315721b6a95f2a4a46a92b00;

    IERC20 internal immutable USD3;
    IERC20 internal immutable USDC;

    constructor(address usd3_, address usdc_) EIP712("USD3RedemptionAuction", "1") {
        if (usd3_ == address(0) || usdc_ == address(0)) revert ZeroAddress();
        USD3 = IERC20(usd3_);
        USDC = IERC20(usdc_);
        _disableInitializers();
    }

    /// @param owner_ Admin (the timelock).
    /// @param settler_ Account that sweeps rounds and supplies the repayment cash.
    /// @param borrower_ MorphoCredit borrower whose debt each sweep's repayment is applied to.
    /// @param maxDiscountBps_ Deepest discount any fill may carry.
    function initialize(address owner_, address settler_, address borrower_, uint16 maxDiscountBps_)
        external
        initializer
    {
        if (owner_ == address(0) || settler_ == address(0) || borrower_ == address(0)) revert ZeroAddress();
        if (maxDiscountBps_ >= BPS) revert InvalidConfig();
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.settler = settler_;
        $.borrower = borrower_;
        $.maxDiscountBps = maxDiscountBps_;
        emit AuctionInitialized(owner_, settler_, borrower_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function cancelNonce(uint256 nonce) external {
        _storage().nonceUsed[msg.sender][nonce] = true;
        emit NonceCancelled(msg.sender, nonce);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function sweep(uint64 round, bytes32 bookRoot, Fill[] calldata fills)
        external
        returns (uint256 sharesBurned, uint256 paidToSellers)
    {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.settler) revert NotSettler();
        if (round > block.timestamp) revert RoundNotClosed();
        if (_pendingLoss()) revert PendingLoss();

        uint256[] memory payouts = new uint256[](fills.length);
        uint256 sourcePayouts;
        for (uint256 i; i < fills.length; ++i) {
            payouts[i] = _check($, round, fills[i], i);
            sharesBurned += fills[i].shares;
            paidToSellers += payouts[i];
            if (fills[i].bid.source != address(0)) sourcePayouts += payouts[i];
        }

        uint256 repaid = IUSD3(address(USD3)).previewRedeem(sharesBurned);
        USDC.safeTransferFrom(msg.sender, address(this), repaid + sourcePayouts);

        for (uint256 i; i < fills.length; ++i) {
            _collect(fills[i], payouts[i]);
        }
        uint256 redeemed = _repayAndRedeem($.borrower, repaid, sharesBurned);

        for (uint256 i; i < fills.length; ++i) {
            Bid calldata b = fills[i].bid;
            if (b.source == address(0)) USDC.safeTransfer(b.owner, payouts[i]);
            emit BidFilled(round, b.owner, b.nonce, b.discountBps, fills[i].shares, payouts[i]);
        }
        if (sourcePayouts > 0) USDC.safeTransfer(msg.sender, sourcePayouts);
        uint256 spread = redeemed - paidToSellers;
        if (spread > 0) USDC.safeTransfer(address(USD3), spread);

        emit Swept(round, bookRoot, repaid, paidToSellers, sharesBurned, spread);
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function setSettler(address settler_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (settler_ == address(0)) revert ZeroAddress();
        $.settler = settler_;
        emit SettlerSet(settler_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setBorrower(address borrower_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (borrower_ == address(0)) revert ZeroAddress();
        $.borrower = borrower_;
        emit BorrowerSet(borrower_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setSource(address source, bool allowed) external {
        AuctionStorage storage $ = _onlyOwner();
        if (source == address(0)) revert ZeroAddress();
        $.isSource[source] = allowed;
        emit SourceSet(source, allowed);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function transferOwnership(address newOwner) external {
        AuctionStorage storage $ = _onlyOwner();
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred($.owner, newOwner);
        $.owner = newOwner;
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function hashBid(Bid calldata b) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(BID_TYPEHASH, b.owner, b.shares, b.discountBps, b.round, b.nonce, b.source))
        );
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return IUSD3(address(USD3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    function usd3() external view returns (address) {
        return address(USD3);
    }

    function usdc() external view returns (address) {
        return address(USDC);
    }

    function owner() external view returns (address) {
        return _storage().owner;
    }

    function settler() external view returns (address) {
        return _storage().settler;
    }

    function borrower() external view returns (address) {
        return _storage().borrower;
    }

    function maxDiscountBps() external view returns (uint16) {
        return _storage().maxDiscountBps;
    }

    function nonceUsed(address owner_, uint256 nonce) external view returns (bool) {
        return _storage().nonceUsed[owner_][nonce];
    }

    function isSource(address source) external view returns (bool) {
        return _storage().isSource[source];
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Validates fill `i` against its signed bid, consumes the bid's nonce and returns the seller's payout.
    function _check(AuctionStorage storage $, uint64 round, Fill calldata f, uint256 i) internal returns (uint256) {
        Bid calldata b = f.bid;
        if (b.round != round) revert WrongRound(i);
        if (ECDSA.recover(hashBid(b), f.signature) != b.owner) revert BadSignature(i);
        if ($.nonceUsed[b.owner][b.nonce]) revert NonceUsed(i);
        $.nonceUsed[b.owner][b.nonce] = true;
        if (b.discountBps > $.maxDiscountBps) revert InvalidDiscount(i);
        if (f.shares == 0 || f.shares > b.shares) revert InvalidFill(i);
        if (b.source != address(0) && !$.isSource[b.source]) revert UnknownSource(i);
        return quote(f.shares, b.discountBps);
    }

    /// @dev Brings a fill's shares into this contract: from the owner's wallet under their permit, or from the source
    /// with its payout, checking the source delivered exactly.
    function _collect(Fill calldata f, uint256 payout) internal {
        Bid calldata b = f.bid;
        if (b.source == address(0)) {
            if (f.auth.length != 0) _permit(b.owner, b.shares, f.auth);
            USD3.safeTransferFrom(b.owner, address(this), f.shares);
            return;
        }
        uint256 before = USD3.balanceOf(address(this));
        USDC.forceApprove(b.source, payout);
        IRedemptionSource(b.source).deliver(b.owner, f.shares, payout, f.auth);
        USDC.forceApprove(b.source, 0);
        if (USD3.balanceOf(address(this)) - before != f.shares) revert ShortDelivery(b.source);
    }

    /// @dev Submits the owner's USD3 permit. A failure (for example someone submitted it first) is ignored; the
    /// transfer that follows needs the allowance either way.
    function _permit(address owner_, uint256 value, bytes calldata auth) internal {
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(auth, (uint256, uint8, bytes32, bytes32));
        try IERC20Permit(address(USD3)).permit(owner_, address(this), value, deadline, v, r, s) {} catch {}
    }

    /// @dev Applies `repaid` to the borrower's MorphoCredit debt through the protocol Helper, then redeems `shares`
    /// with no loss tolerance. Returns the USDC the redemption paid.
    function _repayAndRedeem(address borrower_, uint256 repaid, uint256 shares) internal returns (uint256 redeemed) {
        IUSD3 usd3_ = IUSD3(address(USD3));
        address helper = IMorphoCredit(address(usd3_.morphoCredit())).helper();
        USDC.forceApprove(helper, repaid);
        IHelper(helper).repay(usd3_.marketParams(), repaid, borrower_, "");
        USDC.forceApprove(helper, 0);
        redeemed = usd3_.redeem(shares, address(this), address(this), 0);
    }

    function _onlyOwner() internal view returns (AuctionStorage storage $) {
        $ = _storage();
        if (msg.sender != $.owner) revert NotOwner();
    }

    /// @dev Same predicate as USD3's internal pending-loss check: live NAV below recorded totalAssets means a loss
    /// that `report()` has not recognised, and pricing against the higher totalAssets would overpay sellers.
    function _pendingLoss() internal view returns (bool) {
        IUSD3 v = IUSD3(address(USD3));
        return v.nav() + 2 < v.totalAssets();
    }

    function _storage() internal pure returns (AuctionStorage storage $) {
        assembly {
            $.slot := AUCTION_STORAGE_LOCATION
        }
    }
}
