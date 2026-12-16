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
import {IMorphoBlueMarket} from "./interfaces/IMorphoBlueMarket.sol";

/// @title USD3RedemptionAuction
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3RedemptionAuction`.
/// @dev Deployed behind a TransparentUpgradeableProxy; all mutable state lives in the ERC-7201 namespace
/// `3jane.storage.USD3RedemptionAuction`. The EIP-712 domain is rebuilt for the proxy's address at call time.
///
/// The cash backing claims lives in USD3 as `auctionReservedLiquidity`, which USD3 lets only this contract withdraw.
/// A claim takes the seller's shares, withdraws NAV less their discount from the reserve and burns the remaining
/// shares through `USD3.auctionUpdate`, so every share sold is burned and the discount stays in USD3. The contract
/// holds no funds between transactions.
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
        uint16 maxDiscountBps;
        uint64 claimPeriod;
        mapping(uint64 round => Round) rounds;
        mapping(bytes32 bidDigest => bool) claimed;
        mapping(address source => bool) isSource;
    }

    /// @dev What a source claim carries through the flash loan.
    struct Sale {
        address owner;
        address source;
        uint64 round;
        uint16 discountBps;
        uint256 shares;
        uint256 payout;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1)) &
    /// ~bytes32(uint256(0xff))
    bytes32 internal constant AUCTION_STORAGE_LOCATION =
        0x00438b5b786fda69569a614a8f8f6caf36ce0e96315721b6a95f2a4a46a92b00;

    IERC20 internal immutable USD3;
    IERC20 internal immutable USDC;
    IMorphoBlueMarket internal immutable MORPHO;

    /// @param morpho_ Morpho Blue singleton, the flash-loan source for source claims.
    constructor(address usd3_, address usdc_, address morpho_) EIP712("USD3RedemptionAuction", "1") {
        if (usd3_ == address(0) || usdc_ == address(0) || morpho_ == address(0)) revert ZeroAddress();
        USD3 = IERC20(usd3_);
        USDC = IERC20(usdc_);
        MORPHO = IMorphoBlueMarket(morpho_);
        _disableInitializers();
    }

    /// @param owner_ Admin (the timelock).
    /// @param settler_ Account that funds the reserve and opens rounds.
    /// @param borrower_ MorphoCredit borrower whose debt `fundReserve` repays.
    /// @param maxDiscountBps_ Deepest discount any bid may carry.
    /// @param claimPeriod_ Seconds an opened round accepts claims.
    function initialize(
        address owner_,
        address settler_,
        address borrower_,
        uint16 maxDiscountBps_,
        uint64 claimPeriod_
    ) external initializer {
        if (owner_ == address(0) || settler_ == address(0) || borrower_ == address(0)) {
            revert ZeroAddress();
        }
        if (maxDiscountBps_ >= BPS || claimPeriod_ == 0) revert InvalidConfig();
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.settler = settler_;
        $.borrower = borrower_;
        $.maxDiscountBps = maxDiscountBps_;
        $.claimPeriod = claimPeriod_;
        emit AuctionInitialized(owner_, settler_, borrower_);
    }

    /*//////////////////////////////////////////////////////////////
                                SETTLER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function fundReserve(uint256 assets) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.settler) revert NotSettler();
        USDC.safeTransferFrom(msg.sender, address(this), assets);

        IUSD3 usd3_ = IUSD3(address(USD3));
        address helper = IMorphoCredit(address(usd3_.morphoCredit())).helper();
        USDC.forceApprove(helper, assets);
        IHelper(helper).repay(usd3_.marketParams(), assets, $.borrower, "");
        USDC.forceApprove(helper, 0);

        uint256 reserve_ = usd3_.auctionReservedLiquidity() + assets;
        usd3_.auctionUpdate(reserve_, 0);
        emit ReserveFunded(assets, reserve_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function openRound(uint64 round, bytes32 root) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.settler) revert NotSettler();
        if (round > block.timestamp) revert RoundNotOver();
        if (root == bytes32(0)) revert InvalidConfig();
        Round storage r = $.rounds[round];
        if (r.root != bytes32(0)) revert RoundAlreadyOpened();

        uint64 deadline = uint64(block.timestamp) + $.claimPeriod;
        r.root = root;
        r.deadline = deadline;
        emit RoundOpened(round, root, deadline);
    }

    /*//////////////////////////////////////////////////////////////
                                 CLAIM
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function claim(Claim calldata c, bytes calldata auth) external returns (uint256 payout) {
        uint256 shares = c.allocated;
        payout = _check(c);
        Sale memory sale = Sale({
            owner: msg.sender,
            source: c.bid.source,
            round: c.bid.round,
            discountBps: c.bid.discountBps,
            shares: shares,
            payout: payout
        });

        if (sale.source == address(0)) {
            if (auth.length != 0) _permit(shares, auth);
            USD3.safeTransferFrom(msg.sender, address(this), shares);
            _sell(sale, msg.sender);
        } else {
            // The source needs the payout before it can release the shares; borrow it and repay it from the sale.
            MORPHO.flashLoan(address(USDC), payout, abi.encode(sale, auth));
        }
    }

    /// @inheritdoc IUSD3RedemptionAuction
    /// @dev Morpho Blue calls this only on the account that took the loan, and this contract takes one only in `claim`.
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        if (msg.sender != address(MORPHO)) revert NotMorpho();
        (Sale memory sale, bytes memory auth) = abi.decode(data, (Sale, bytes));

        uint256 before = USD3.balanceOf(address(this));
        USDC.forceApprove(sale.source, assets);
        IRedemptionSource(sale.source).deliver(sale.owner, sale.shares, assets, auth);
        USDC.forceApprove(sale.source, 0);
        if (USD3.balanceOf(address(this)) - before != sale.shares) revert ShortDelivery(sale.source);

        _sell(sale, address(this));
        USDC.forceApprove(address(MORPHO), assets);
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IUSD3RedemptionAuction
    function releaseReserve(uint256 assets) external {
        _onlyOwner();
        IUSD3 usd3_ = IUSD3(address(USD3));
        uint256 reserve_ = usd3_.auctionReservedLiquidity() - assets;
        usd3_.auctionUpdate(reserve_, 0);
        emit ReserveReleased(assets, reserve_);
    }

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

    /// @inheritdoc IUSD3RedemptionAuction
    function reserve() external view returns (uint256) {
        return IUSD3(address(USD3)).auctionReservedLiquidity();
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

    function claimed(address owner_, Bid calldata bid) external view returns (bool) {
        return _storage().claimed[hashBid(owner_, bid)];
    }

    function usd3() external view returns (address) {
        return address(USD3);
    }

    function usdc() external view returns (address) {
        return address(USDC);
    }

    function morpho() external view returns (address) {
        return address(MORPHO);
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

    /// @dev Checks the caller's signed bid and its allocation in the round's root and marks the bid claimed. Returns
    /// the payout for the whole allocation.
    function _check(Claim calldata c) internal returns (uint256 payout) {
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
        // One claim per signed bid, so no number of leaves for one bid sells more than it signed.
        if ($.claimed[digest]) revert AlreadyClaimed();
        if (c.allocated == 0 || c.allocated > bid.shares) revert InvalidClaim();
        $.claimed[digest] = true;

        payout = quote(c.allocated, bid.discountBps);
        if (payout > IUSD3(address(USD3)).auctionReservedLiquidity()) revert InsufficientReserve();
    }

    /// @dev With `sale.shares` held here: withdraws the payout from the reserve to `receiver`, lowers the reserve by it
    /// and burns the shares the withdrawal did not, so all of them are burned and the discount stays in USD3.
    function _sell(Sale memory sale, address receiver) internal {
        IUSD3 usd3_ = IUSD3(address(USD3));
        uint256 withdrawn = usd3_.withdraw(sale.payout, receiver, address(this), 0);
        uint256 discountShares = sale.shares - withdrawn;
        usd3_.auctionUpdate(usd3_.auctionReservedLiquidity() - sale.payout, discountShares);
        emit Claimed(sale.round, sale.owner, sale.source, sale.discountBps, sale.shares, sale.payout, discountShares);
    }

    /// @dev Submits the caller's USD3 permit. A failure (for example someone submitted this permit first) is ignored;
    /// the transfer that follows needs the allowance either way.
    function _permit(uint256 value, bytes calldata auth) internal {
        (uint256 deadline, uint8 v, bytes32 r, bytes32 s) = abi.decode(auth, (uint256, uint8, bytes32, bytes32));
        try IERC20Permit(address(USD3)).permit(msg.sender, address(this), value, deadline, v, r, s) {} catch {}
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
