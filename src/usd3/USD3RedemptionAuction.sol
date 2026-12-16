// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EIP712} from "../../lib/openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {MerkleProof} from "../../lib/openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {SignatureChecker} from "../../lib/openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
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
/// `claim` checks the caller's signed bid and its allocation against the round's root, takes the shares, applies their
/// NAV from the round's funding to the borrower's MorphoCredit debt through the protocol Helper and redeems the shares
/// from USD3 in
/// the same transaction, so the cash the repayment adds is consumed before anyone else can withdraw it. The caller gets
/// NAV less their discount; the difference goes to USD3 rather than to the debt, which would hand it to the borrower.
contract USD3RedemptionAuction is IUSD3RedemptionAuction, Initializable, EIP712 {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    bytes32 public constant BID_TYPEHASH =
        keccak256("Bid(address owner,uint256 shares,uint16 discountBps,uint64 round,address source)");

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuction
    struct AuctionStorage {
        address owner;
        address settler;
        address borrower;
        address refundRecipient;
        uint16 maxDiscountBps;
        uint64 claimPeriod;
        uint256 reserved;
        mapping(uint64 round => Round) rounds;
        mapping(bytes32 bidDigest => uint256) claimed;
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
    /// @param settler_ Account that opens rounds.
    /// @param borrower_ MorphoCredit borrower whose debt each claim's repayment is applied to.
    /// @param refundRecipient_ Receives each closed round's unused funding.
    /// @param maxDiscountBps_ Deepest discount any allocation may carry.
    /// @param claimPeriod_ Seconds an opened round accepts claims.
    function initialize(
        address owner_,
        address settler_,
        address borrower_,
        address refundRecipient_,
        uint16 maxDiscountBps_,
        uint64 claimPeriod_
    ) external initializer {
        if (owner_ == address(0) || settler_ == address(0) || borrower_ == address(0)) {
            revert ZeroAddress();
        }
        if (refundRecipient_ == address(0)) revert ZeroAddress();
        if (maxDiscountBps_ >= BPS || claimPeriod_ == 0) revert InvalidConfig();
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.settler = settler_;
        $.borrower = borrower_;
        $.refundRecipient = refundRecipient_;
        $.maxDiscountBps = maxDiscountBps_;
        $.claimPeriod = claimPeriod_;
        emit AuctionInitialized(owner_, settler_, borrower_);
        emit RefundRecipientSet(refundRecipient_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function openRound(uint64 round, bytes32 root, uint256 funding) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.settler) revert NotSettler();
        if (round > block.timestamp) revert RoundNotOver();
        if (root == bytes32(0)) revert InvalidConfig();
        Round storage r = $.rounds[round];
        if (r.root != bytes32(0)) revert RoundAlreadyOpened();
        if (USDC.balanceOf(address(this)) < $.reserved + funding) revert InsufficientFunding();

        uint64 deadline = uint64(block.timestamp) + $.claimPeriod;
        r.root = root;
        r.deadline = deadline;
        r.funding = funding;
        $.reserved += funding;
        emit RoundOpened(round, root, funding, deadline);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function claim(Claim calldata c, uint256 shares, bytes calldata auth) external returns (uint256 payout) {
        uint256 repaid;
        (repaid, payout) = _reserve(c, shares);
        _settle(c.bid, shares, payout, repaid, auth);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function closeRound(uint64 round) external {
        AuctionStorage storage $ = _storage();
        Round storage r = $.rounds[round];
        if (block.timestamp <= r.deadline) revert ClaimPeriodActive();
        uint256 returned = r.funding;
        r.funding = 0;
        $.reserved -= returned;
        if (returned > 0) USDC.safeTransfer($.refundRecipient, returned);
        emit RoundClosed(round, returned);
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
    function setRefundRecipient(address refundRecipient_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (refundRecipient_ == address(0)) revert ZeroAddress();
        $.refundRecipient = refundRecipient_;
        emit RefundRecipientSet(refundRecipient_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setSource(address source, bool allowed) external {
        AuctionStorage storage $ = _onlyOwner();
        if (source == address(0)) revert ZeroAddress();
        $.isSource[source] = allowed;
        emit SourceSet(source, allowed);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setClaimPeriod(uint64 claimPeriod_) external {
        AuctionStorage storage $ = _onlyOwner();
        if (claimPeriod_ == 0) revert InvalidConfig();
        $.claimPeriod = claimPeriod_;
        emit ClaimPeriodSet(claimPeriod_);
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
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return IUSD3(address(USD3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    function getRound(uint64 round) external view returns (Round memory) {
        return _storage().rounds[round];
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function hashBid(address owner_, Bid calldata bid) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(BID_TYPEHASH, owner_, bid.shares, bid.discountBps, bid.round, bid.source))
        );
    }

    function claimed(address owner_, Bid calldata bid) external view returns (uint256) {
        return _storage().claimed[hashBid(owner_, bid)];
    }

    function reserved() external view returns (uint256) {
        return _storage().reserved;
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

    function refundRecipient() external view returns (address) {
        return _storage().refundRecipient;
    }

    function maxDiscountBps() external view returns (uint16) {
        return _storage().maxDiscountBps;
    }

    function claimPeriod() external view returns (uint64) {
        return _storage().claimPeriod;
    }

    function isSource(address source) external view returns (bool) {
        return _storage().isSource[source];
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _leaf(address owner_, Claim calldata c) internal pure returns (bytes32) {
        return keccak256(
            bytes.concat(keccak256(abi.encode(c.bid.round, owner_, c.allocated, c.bid.discountBps, c.bid.source)))
        );
    }

    /// @dev Checks the caller's signed bid and its allocation in the round's root, records the claim against the bid
    /// and draws its repayment from the round's funding. Returns the repayment (NAV of `shares`) and the payout.
    function _reserve(Claim calldata c, uint256 shares) internal returns (uint256 repaid, uint256 payout) {
        AuctionStorage storage $ = _storage();
        Bid calldata bid = c.bid;
        Round storage r = $.rounds[bid.round];
        if (block.timestamp > r.deadline) revert ClaimPeriodOver();
        if (_pendingLoss()) revert PendingLoss();
        if (bid.discountBps > $.maxDiscountBps) revert InvalidDiscount();
        if (bid.source != address(0) && !$.isSource[bid.source]) revert UnknownSource();

        bytes32 digest = hashBid(msg.sender, bid);
        if (!SignatureChecker.isValidSignatureNow(msg.sender, digest, c.signature)) revert BadSignature();
        if (!MerkleProof.verifyCalldata(c.proof, r.root, _leaf(msg.sender, c))) revert InvalidProof();
        // Fills are totalled per signed bid, so no number of leaves for one bid redeems more than it signed.
        uint256 claimedAfter = $.claimed[digest] + shares;
        if (shares == 0 || claimedAfter > c.allocated || c.allocated > bid.shares) revert InvalidClaim();
        $.claimed[digest] = claimedAfter;

        repaid = IUSD3(address(USD3)).previewRedeem(shares);
        payout = quote(shares, bid.discountBps);
        // A source claim fronts the payout from the round's funding until the redemption returns it.
        uint256 needed = bid.source == address(0) ? repaid : repaid + payout;
        if (needed > r.funding) revert InsufficientFunding();
        r.funding -= repaid;
        $.reserved -= repaid;
    }

    /// @dev Collects the shares, repays and redeems, pays a wallet claimant and returns the discount to USD3.
    function _settle(Bid calldata bid, uint256 shares, uint256 payout, uint256 repaid, bytes calldata auth) internal {
        address source = bid.source;
        _collect(source, shares, payout, auth);
        uint256 redeemed = _repayAndRedeem(_storage().borrower, repaid, shares);
        if (source == address(0)) USDC.safeTransfer(msg.sender, payout);
        uint256 spread = redeemed - payout;
        if (spread > 0) USDC.safeTransfer(address(USD3), spread);
        emit Claimed(bid.round, msg.sender, source, bid.discountBps, shares, payout, repaid, spread);
    }

    /// @dev Brings the claimed shares into this contract: from the caller's wallet, submitting their permit first if
    /// given, or from the source with its payout, checking the source delivered exactly.
    function _collect(address source, uint256 shares, uint256 payout, bytes calldata auth) internal {
        if (source == address(0)) {
            if (auth.length != 0) _permit(shares, auth);
            USD3.safeTransferFrom(msg.sender, address(this), shares);
            return;
        }
        uint256 before = USD3.balanceOf(address(this));
        USDC.forceApprove(source, payout);
        IRedemptionSource(source).deliver(msg.sender, shares, payout, auth);
        USDC.forceApprove(source, 0);
        if (USD3.balanceOf(address(this)) - before != shares) revert ShortDelivery(source);
    }

    /// @dev Submits the caller's USD3 permit. A failure (for example someone submitted this permit first) is ignored;
    /// the transfer that follows needs the allowance either way.
    function _permit(uint256 value, bytes calldata auth) internal {
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(auth, (uint256, uint8, bytes32, bytes32));
        try IERC20Permit(address(USD3)).permit(msg.sender, address(this), value, deadline, v, r, s) {} catch {}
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
