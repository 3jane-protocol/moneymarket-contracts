// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "../../lib/openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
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
/// @dev Implementation for a TransparentUpgradeableProxy. USD3 and USDC are implementation immutables; all mutable
/// state lives in the ERC-7201 namespace `3jane.storage.USD3RedemptionAuction`, so the contract uses no sequential
/// storage slots. The owner is meant to be a 3Jane timelock, the root poster a multisig that can post rounds without
/// a delay, and the proxy's admin the ProxyAdmin owned by the 7-day timelock; none of these addresses is fixed in code.
///
/// The owner funds the proxy by plain USDC transfers and can withdraw any balance at any time. Shares that are not in
/// a holder's wallet are delivered by allowlisted `IRedemptionSource` contracts.
contract USD3RedemptionAuction is IUSD3RedemptionAuction, Initializable {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    /// @notice Base units of USDC each claim repays beyond the NAV it redeems. The repayment reaches USD3 as waUSDC
    /// liquidity through three round-downs (the Helper's wrap, USD3's valuation of the waUSDC and TokenizedStrategy's
    /// conversion of the withdraw limit to shares), so without a margin the redemption can find a few units less than
    /// it needs when USD3 has no other spare cash. The margin reduces the borrower's debt like the rest of the
    /// repayment.
    uint256 public constant REPAY_MARGIN = 10;

    struct Round {
        bytes32 root;
        uint64 deadline;
    }

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuction
    struct AuctionStorage {
        address owner;
        address borrower;
        address spreadRecipient;
        uint256 accruedSpread;
        address operator;
        address idleRecipient;
        mapping(address source => bool) isSource;
        mapping(uint64 round => Round) rounds;
        mapping(bytes32 leaf => bool) claimed;
        address rootPoster;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuction")) - 1)) &
    /// ~bytes32(uint256(0xff))
    bytes32 internal constant AUCTION_STORAGE_LOCATION =
        0x00438b5b786fda69569a614a8f8f6caf36ce0e96315721b6a95f2a4a46a92b00;

    IUSD3 public immutable usd3;
    IERC20 public immutable usdc;

    modifier onlyOwner() {
        if (msg.sender != _storage().owner) revert NotOwner();
        _;
    }

    constructor(address usd3_, address usdc_) {
        if (usd3_ == address(0) || usdc_ == address(0)) revert ZeroAddress();
        usd3 = IUSD3(usd3_);
        usdc = IERC20(usdc_);
        _disableInitializers();
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function initialize(address owner_, address borrower_, address rootPoster_) external initializer {
        if (owner_ == address(0) || borrower_ == address(0) || rootPoster_ == address(0)) revert ZeroAddress();
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.borrower = borrower_;
        $.rootPoster = rootPoster_;
        $.spreadRecipient = address(usd3);
        emit OwnershipTransferred(address(0), owner_);
        emit BorrowerSet(borrower_);
        emit RootPosterSet(rootPoster_);
        emit SpreadRecipientSet(address(usd3));
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function openRound(uint64 round, bytes32 root, uint64 deadline) external {
        if (msg.sender != _storage().rootPoster) revert NotRootPoster();
        if (root == bytes32(0) || deadline < block.timestamp) revert InvalidRound();
        Round storage r = _storage().rounds[round];
        if (r.root != bytes32(0)) revert RoundAlreadyOpened();
        r.root = root;
        r.deadline = deadline;
        emit RoundOpened(round, root, deadline);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function claim(uint64 round, uint256 shares, uint16 discountBps, address source, bytes32[] calldata proof)
        external
        returns (uint256 payout)
    {
        AuctionStorage storage $ = _storage();
        Round memory r = $.rounds[round];
        if (block.timestamp > r.deadline) revert ClaimPeriodOver();
        if (discountBps == 0) revert ZeroDiscount();
        bytes32 node = leaf(round, msg.sender, shares, discountBps, source);
        if (!MerkleProof.verifyCalldata(proof, r.root, node)) revert InvalidProof();
        if ($.claimed[node]) revert AlreadyClaimed();
        $.claimed[node] = true;
        // Same predicate as USD3's: live NAV below recorded totalAssets is a loss `report()` has not recognised, and
        // pricing against the higher totalAssets would overpay.
        if (usd3.nav() + 2 < usd3.totalAssets()) revert PendingLoss();

        payout = quote(shares, discountBps);
        uint256 repaid = usd3.previewRedeem(shares) + REPAY_MARGIN;
        // Accrued spread is owed to the spread recipient and never funds a claim.
        if (usdc.balanceOf(address(this)) - $.accruedSpread < (source == address(0) ? repaid : repaid + payout)) {
            revert InsufficientFunds();
        }

        if (source == address(0)) {
            IERC20(address(usd3)).safeTransferFrom(msg.sender, address(this), shares);
        } else {
            if (!$.isSource[source]) revert UnknownSource();
            _deliver(source, msg.sender, shares, payout);
        }

        // Repaying first adds the cash the redemption then takes, in the same transaction.
        address helper = IMorphoCredit(address(usd3.morphoCredit())).helper();
        usdc.forceApprove(helper, repaid);
        IHelper(helper).repay(usd3.marketParams(), repaid, $.borrower, "");
        usdc.forceApprove(helper, 0);
        uint256 redeemed = usd3.redeem(shares, address(this), address(this), 0);

        if (source == address(0)) usdc.safeTransfer(msg.sender, payout);
        // The spread accrues for the spread recipient rather than reducing the debt, which would hand it to the
        // borrower.
        uint256 spread = redeemed - payout;
        $.accruedSpread += spread;
        emit Claimed(round, msg.sender, shares, discountBps, source, payout, spread);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function sweepSpread() external returns (uint256 amount) {
        AuctionStorage storage $ = _storage();
        amount = $.accruedSpread;
        $.accruedSpread = 0;
        address recipient = $.spreadRecipient;
        if (amount > 0) usdc.safeTransfer(recipient, amount);
        emit SpreadSwept(recipient, amount);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function withdrawIdle(uint256 amount) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.operator) revert NotOperator();
        address recipient = $.idleRecipient;
        if (recipient == address(0)) revert ZeroAddress();
        if (amount > usdc.balanceOf(address(this)) - $.accruedSpread) revert InsufficientFunds();
        usdc.safeTransfer(recipient, amount);
        emit IdleWithdrawn(recipient, amount);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setOperator(address operator_) external onlyOwner {
        _storage().operator = operator_;
        emit OperatorSet(operator_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setRootPoster(address rootPoster_) external onlyOwner {
        _storage().rootPoster = rootPoster_;
        emit RootPosterSet(rootPoster_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setIdleRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        _storage().idleRecipient = recipient;
        emit IdleRecipientSet(recipient);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setSpreadRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        _storage().spreadRecipient = recipient;
        emit SpreadRecipientSet(recipient);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setSource(address source, bool allowed) external onlyOwner {
        if (source == address(0)) revert ZeroAddress();
        _storage().isSource[source] = allowed;
        emit SourceSet(source, allowed);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function setBorrower(address borrower_) external onlyOwner {
        if (borrower_ == address(0)) revert ZeroAddress();
        _storage().borrower = borrower_;
        emit BorrowerSet(borrower_);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        AuctionStorage storage $ = _storage();
        emit OwnershipTransferred($.owner, newOwner);
        $.owner = newOwner;
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function withdraw(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        if (token == address(usdc) && usdc.balanceOf(address(this)) < _storage().accruedSpread) {
            revert InsufficientFunds();
        }
        emit Withdrawn(token, to, amount);
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return usd3.convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function leaf(uint64 round, address holder, uint256 shares, uint16 discountBps, address source)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            bytes.concat(
                keccak256(abi.encode(block.chainid, address(this), round, holder, shares, discountBps, source))
            )
        );
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function owner() external view returns (address) {
        return _storage().owner;
    }

    /// @inheritdoc IUSD3RedemptionAuction
    function borrower() external view returns (address) {
        return _storage().borrower;
    }

    function spreadRecipient() external view returns (address) {
        return _storage().spreadRecipient;
    }

    function operator() external view returns (address) {
        return _storage().operator;
    }

    function rootPoster() external view returns (address) {
        return _storage().rootPoster;
    }

    function idleRecipient() external view returns (address) {
        return _storage().idleRecipient;
    }

    function accruedSpread() external view returns (uint256) {
        return _storage().accruedSpread;
    }

    function isSource(address source) external view returns (bool) {
        return _storage().isSource[source];
    }

    function rounds(uint64 round) external view returns (bytes32 root, uint64 deadline) {
        Round storage r = _storage().rounds[round];
        return (r.root, r.deadline);
    }

    function claimed(bytes32 leaf_) external view returns (bool) {
        return _storage().claimed[leaf_];
    }

    /// @dev Hands the payout to `source`, which frees `holder`'s shares and delivers them here.
    function _deliver(address source, address holder, uint256 shares, uint256 payout) internal {
        uint256 before = IERC20(address(usd3)).balanceOf(address(this));
        usdc.forceApprove(source, payout);
        IRedemptionSource(source).deliver(holder, shares, payout);
        usdc.forceApprove(source, 0);
        if (IERC20(address(usd3)).balanceOf(address(this)) - before != shares) revert ShortDelivery();
    }

    function _storage() internal pure returns (AuctionStorage storage $) {
        assembly {
            $.slot := AUCTION_STORAGE_LOCATION
        }
    }
}
