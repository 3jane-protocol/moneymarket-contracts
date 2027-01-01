// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "../../lib/openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IUSD3RedemptionAuctionV2} from "./interfaces/IUSD3RedemptionAuctionV2.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";
import {IMorphoBlueFlashLoan} from "./interfaces/IMorphoBlueFlashLoan.sol";

/// @title USD3RedemptionAuctionV2
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3RedemptionAuctionV2`.
/// @dev Implementation for a TransparentUpgradeableProxy. USD3, USDC and Morpho Blue are implementation immutables; all
/// mutable state lives in the ERC-7201 namespace `3jane.storage.USD3RedemptionAuctionV2`, so the contract uses no
/// sequential storage slots. The owner is meant to be a 3Jane timelock, the root poster a multisig that can post rounds
/// without a delay, and the proxy's admin the ProxyAdmin owned by the 7-day timelock.
///
/// Between transactions this contract holds no USD3 and no USDC other than accrued spread: a wallet claim redeems the
/// shares and pays the winner in the same call, and a source claim's flash loan is repaid before `claim` returns.
/// Because each claim is self-funded, a claim cannot spend another claim's funds.
contract USD3RedemptionAuctionV2 is IUSD3RedemptionAuctionV2, Initializable {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    /// @notice Fewest shares a claim may take (1 USD3), unless it takes the rest of the allocation. The unwinder's
    /// price floor rounds down, so a looper selling a share or two could be paid nothing.
    uint256 public constant MIN_CLAIM_SHARES = 1e6;

    /// @notice Deepest discount to NAV any claim is paid at (8%), wallet or source. Matches the deployed unwinder's
    /// `maxDiscountBps`, which enforces the same floor for loopers on its own.
    uint16 public constant MAX_DISCOUNT_BPS = 800;

    struct Round {
        bytes32 root;
        uint64 deadline;
        uint192 drawn;
    }

    /// @custom:storage-location erc7201:3jane.storage.USD3RedemptionAuctionV2
    struct AuctionStorage {
        address owner;
        address rootPoster;
        address spreadRecipient;
        uint256 roundCap;
        mapping(address source => bool) isSource;
        mapping(uint64 round => Round) rounds;
        mapping(bytes32 leaf => uint256) claimedShares;
        // Hash of the flash loan in flight, so `onMorphoFlashLoan` acts only on the loan `claim` just requested.
        bytes32 pendingFlashLoan;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("3jane.storage.USD3RedemptionAuctionV2")) - 1)) &
    /// ~bytes32(uint256(0xff))
    bytes32 internal constant AUCTION_STORAGE_LOCATION =
        0x1b375496520d442140fd78e9ecfb202cb1af632e7bfe84b42a66a6d640207800;

    IUSD3 public immutable usd3;
    IERC20 public immutable usdc;
    address public immutable morpho;

    modifier onlyOwner() {
        if (msg.sender != _storage().owner) revert NotOwner();
        _;
    }

    constructor(address usd3_, address usdc_, address morpho_) {
        if (usd3_ == address(0) || usdc_ == address(0) || morpho_ == address(0)) revert ZeroAddress();
        usd3 = IUSD3(usd3_);
        usdc = IERC20(usdc_);
        morpho = morpho_;
        _disableInitializers();
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function initialize(address owner_, address rootPoster_, address spreadRecipient_, uint256 roundCap_)
        external
        initializer
    {
        if (owner_ == address(0) || rootPoster_ == address(0) || spreadRecipient_ == address(0)) {
            revert ZeroAddress();
        }
        AuctionStorage storage $ = _storage();
        $.owner = owner_;
        $.rootPoster = rootPoster_;
        $.spreadRecipient = spreadRecipient_;
        $.roundCap = roundCap_;
        emit OwnershipTransferred(address(0), owner_);
        emit RootPosterSet(rootPoster_);
        emit SpreadRecipientSet(spreadRecipient_);
        emit RoundCapSet(roundCap_);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function openRound(uint64 round, bytes32 root, uint64 deadline) external {
        if (msg.sender != _storage().rootPoster) revert NotRootPoster();
        if (root == bytes32(0) || deadline == 0 || deadline < block.timestamp) revert InvalidRound();
        Round storage r = _storage().rounds[round];
        if (r.root != bytes32(0)) revert RoundAlreadyOpened();
        r.root = root;
        r.deadline = deadline;
        emit RoundOpened(round, root, deadline);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function closeRound(uint64 round) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != $.rootPoster && msg.sender != $.owner) revert NotAuthorized();
        Round storage r = $.rounds[round];
        if (r.root == bytes32(0)) revert InvalidRound();
        if (r.deadline == 0 || block.timestamp > r.deadline) revert ClaimPeriodOver();
        r.deadline = 0;
        emit RoundClosed(round);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function claim(
        uint64 round,
        uint256 allocation,
        uint16 discountBps,
        address source,
        uint256 shares,
        bytes32[] calldata proof
    ) external returns (uint256 payout) {
        Round storage r = _consume(round, allocation, discountBps, shares, proof);
        // A root cannot sell anyone's shares below NAV less 8%, whatever the source.
        if (discountBps > MAX_DISCOUNT_BPS) revert InvalidDiscount();
        // Same predicate as USD3's: live NAV below recorded totalAssets is a loss `report()` has not recognised, and
        // pricing against the higher totalAssets would overpay.
        if (usd3.nav() + 2 < usd3.totalAssets()) revert PendingLoss();

        payout = quote(shares, discountBps);
        uint256 spread = _sell(source, shares, payout);
        // The round's draw on USD3 is the whole redemption, payout plus spread.
        uint256 drawn = r.drawn + payout + spread;
        if (drawn > _storage().roundCap) revert RoundCapExceeded();
        r.drawn = uint192(drawn);
        emit Claimed(round, msg.sender, shares, discountBps, source, payout, spread);
    }

    /// @notice Morpho Blue's flash-loan callback for a source claim: hands the loaned payout to the source, which
    /// delivers the holder's shares, then redeems them from USD3 so Morpho Blue can pull the payout back and the spread
    /// stays here.
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        AuctionStorage storage $ = _storage();
        if (msg.sender != morpho || keccak256(data) != $.pendingFlashLoan) revert UnexpectedCallback();
        delete $.pendingFlashLoan;
        (address source, address holder, uint256 shares) = abi.decode(data, (address, address, uint256));
        _deliver(source, holder, shares, assets);
        usd3.redeem(shares, address(this), address(this), 0);
        usdc.forceApprove(morpho, assets);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function sweepSpread() external returns (uint256 amount) {
        amount = usdc.balanceOf(address(this));
        address recipient = _storage().spreadRecipient;
        if (amount > 0) usdc.safeTransfer(recipient, amount);
        emit SpreadSwept(recipient, amount);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function setSource(address source, bool allowed) external onlyOwner {
        if (source == address(0)) revert ZeroAddress();
        _storage().isSource[source] = allowed;
        emit SourceSet(source, allowed);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function setRootPoster(address rootPoster_) external onlyOwner {
        _storage().rootPoster = rootPoster_;
        emit RootPosterSet(rootPoster_);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function setSpreadRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        _storage().spreadRecipient = recipient;
        emit SpreadRecipientSet(recipient);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function setRoundCap(uint256 cap) external onlyOwner {
        _storage().roundCap = cap;
        emit RoundCapSet(cap);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        AuctionStorage storage $ = _storage();
        emit OwnershipTransferred($.owner, newOwner);
        $.owner = newOwner;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function withdraw(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit Withdrawn(token, to, amount);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function quote(uint256 shares, uint16 discountBps) public view returns (uint256) {
        return usd3.convertToAssets(shares) * (BPS - discountBps) / BPS;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function leaf(uint64 round, address holder, uint256 allocation, uint16 discountBps) public view returns (bytes32) {
        return keccak256(
            bytes.concat(keccak256(abi.encode(block.chainid, address(this), round, holder, allocation, discountBps)))
        );
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function owner() external view returns (address) {
        return _storage().owner;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function rootPoster() external view returns (address) {
        return _storage().rootPoster;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function spreadRecipient() external view returns (address) {
        return _storage().spreadRecipient;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function roundCap() external view returns (uint256) {
        return _storage().roundCap;
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function rounds(uint64 round) external view returns (bytes32 root, uint64 deadline, uint256 drawn) {
        Round storage r = _storage().rounds[round];
        return (r.root, r.deadline, r.drawn);
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function claimedShares(bytes32 leaf_) external view returns (uint256) {
        return _storage().claimedShares[leaf_];
    }

    /// @inheritdoc IUSD3RedemptionAuctionV2
    function isSource(address source) external view returns (bool) {
        return _storage().isSource[source];
    }

    /// @dev Checks the caller's allocation against the round's root and records `shares` more of it as claimed.
    function _consume(uint64 round, uint256 allocation, uint16 discountBps, uint256 shares, bytes32[] calldata proof)
        internal
        returns (Round storage r)
    {
        AuctionStorage storage $ = _storage();
        r = $.rounds[round];
        if (r.deadline == 0 || block.timestamp > r.deadline) revert ClaimPeriodOver();
        bytes32 node = leaf(round, msg.sender, allocation, discountBps);
        if (!MerkleProof.verifyCalldata(proof, r.root, node)) revert InvalidProof();
        uint256 claimed_ = $.claimedShares[node] + shares;
        if (claimed_ > allocation) revert ExceedsAllocation();
        if (shares < MIN_CLAIM_SHARES && claimed_ != allocation) revert ClaimTooSmall();
        $.claimedShares[node] = claimed_;
    }

    /// @dev Redeems the caller's `shares` from `source` (zero for the wallet), pays `payout` and returns the spread:
    /// what the redemption returned beyond the payout, left here as USDC.
    function _sell(address source, uint256 shares, uint256 payout) internal returns (uint256 spread) {
        uint256 usdcBefore = usdc.balanceOf(address(this));
        if (source == address(0)) {
            IERC20(address(usd3)).safeTransferFrom(msg.sender, address(this), shares);
            usd3.redeem(shares, address(this), address(this), 0);
            usdc.safeTransfer(msg.sender, payout);
        } else {
            AuctionStorage storage $ = _storage();
            if (!$.isSource[source]) revert UnknownSource();
            bytes memory data = abi.encode(source, msg.sender, shares);
            $.pendingFlashLoan = keccak256(data);
            IMorphoBlueFlashLoan(morpho).flashLoan(address(usdc), payout, data);
        }
        spread = usdc.balanceOf(address(this)) - usdcBefore;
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
