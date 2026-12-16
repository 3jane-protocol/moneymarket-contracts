// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IOracle} from "../../../../src/interfaces/IOracle.sol";
import {IUSD3} from "../../../../src/usd3/interfaces/IUSD3.sol";
import {MathLib} from "../../../../src/libraries/MathLib.sol";
import {SharesMathLib} from "../../../../src/libraries/SharesMathLib.sol";
import {DOMAIN_TYPEHASH, AUTHORIZATION_TYPEHASH} from "../../../../src/libraries/ConstantsLib.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";

interface IMorphoFlashLoanCallback {
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}

/// @title MockMorphoBlue
/// @notice The parts of canonical Morpho Blue the redemption auction and Morpho loop adapter touch: share accounting
/// with Blue's virtual shares, authorization, Blue's health check on borrow and collateral withdrawal, and flash loans.
/// No interest accrues.
/// The fork test runs the same flows against the deployed singleton.
contract MockMorphoBlue {
    using SafeERC20 for IERC20;
    using MathLib for uint256;
    using SharesMathLib for uint256;

    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;

    struct Market {
        uint128 totalSupplyAssets;
        uint128 totalSupplyShares;
        uint128 totalBorrowAssets;
        uint128 totalBorrowShares;
        uint128 lastUpdate;
        uint128 fee;
    }

    struct Position {
        uint256 supplyShares;
        uint128 borrowShares;
        uint128 collateral;
    }

    mapping(bytes32 => Market) public market;
    mapping(bytes32 => mapping(address => Position)) public position;
    mapping(address => mapping(address => bool)) public isAuthorized;
    mapping(address => uint256) public nonce;

    error Unauthorized();
    error Unhealthy();
    error InsufficientLiquidity();

    function setAuthorization(address authorized, bool newIsAuthorized) external {
        isAuthorized[msg.sender][authorized] = newIsAuthorized;
    }

    /// @dev Morpho Blue's signed authorization: EIP-712 over (chainId, this) with sequential nonces.
    function setAuthorizationWithSig(
        IMorphoBlueMarket.Authorization calldata authorization,
        IMorphoBlueMarket.Signature calldata signature
    ) external {
        require(block.timestamp <= authorization.deadline, "signature expired");
        require(authorization.nonce == nonce[authorization.authorizer]++, "invalid nonce");
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01", DOMAIN_SEPARATOR(), keccak256(abi.encode(AUTHORIZATION_TYPEHASH, authorization))
            )
        );
        address signatory = ecrecover(digest, signature.v, signature.r, signature.s);
        require(signatory != address(0) && authorization.authorizer == signatory, "invalid signature");
        isAuthorized[authorization.authorizer][authorization.authorized] = authorization.isAuthorized;
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, block.chainid, address(this)));
    }

    function accrueInterest(IMorphoBlueMarket.MarketParams calldata) external {}

    /// @dev Morpho Blue's fee-free flash loan: lends from this contract's balance, calls back the borrower, pulls the
    /// loan back.
    function flashLoan(address token, uint256 assets, bytes calldata data) external {
        IERC20(token).safeTransfer(msg.sender, assets);
        IMorphoFlashLoanCallback(msg.sender).onMorphoFlashLoan(assets, data);
        IERC20(token).safeTransferFrom(msg.sender, address(this), assets);
    }

    function supply(IMorphoBlueMarket.MarketParams calldata p, uint256 assets, address onBehalf) external {
        Market storage m = market[_id(p)];
        uint256 shares = assets.toSharesDown(m.totalSupplyAssets, m.totalSupplyShares);
        position[_id(p)][onBehalf].supplyShares += shares;
        m.totalSupplyShares += uint128(shares);
        m.totalSupplyAssets += uint128(assets);
        IERC20(p.loanToken).safeTransferFrom(msg.sender, address(this), assets);
    }

    function supplyCollateral(
        IMorphoBlueMarket.MarketParams calldata p,
        uint256 assets,
        address onBehalf,
        bytes calldata
    ) external {
        position[_id(p)][onBehalf].collateral += uint128(assets);
        IERC20(p.collateralToken).safeTransferFrom(msg.sender, address(this), assets);
    }

    function borrow(IMorphoBlueMarket.MarketParams calldata p, uint256 assets, address onBehalf, address receiver)
        external
    {
        if (msg.sender != onBehalf && !isAuthorized[onBehalf][msg.sender]) revert Unauthorized();
        bytes32 id = _id(p);
        Market storage m = market[id];
        uint256 shares = assets.toSharesUp(m.totalBorrowAssets, m.totalBorrowShares);
        position[id][onBehalf].borrowShares += uint128(shares);
        m.totalBorrowShares += uint128(shares);
        m.totalBorrowAssets += uint128(assets);
        if (!_isHealthy(p, id, onBehalf)) revert Unhealthy();
        if (m.totalBorrowAssets > m.totalSupplyAssets) revert InsufficientLiquidity();
        IERC20(p.loanToken).safeTransfer(receiver, assets);
    }

    function repay(
        IMorphoBlueMarket.MarketParams calldata p,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes calldata
    ) external returns (uint256, uint256) {
        bytes32 id = _id(p);
        Market storage m = market[id];
        if (assets > 0) shares = assets.toSharesDown(m.totalBorrowAssets, m.totalBorrowShares);
        else assets = shares.toAssetsUp(m.totalBorrowAssets, m.totalBorrowShares);
        position[id][onBehalf].borrowShares -= uint128(shares);
        m.totalBorrowShares -= uint128(shares);
        m.totalBorrowAssets = uint128(m.totalBorrowAssets > assets ? m.totalBorrowAssets - assets : 0);
        IERC20(p.loanToken).safeTransferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function withdrawCollateral(
        IMorphoBlueMarket.MarketParams calldata p,
        uint256 assets,
        address onBehalf,
        address receiver
    ) external {
        if (msg.sender != onBehalf && !isAuthorized[onBehalf][msg.sender]) revert Unauthorized();
        bytes32 id = _id(p);
        position[id][onBehalf].collateral -= uint128(assets);
        if (!_isHealthy(p, id, onBehalf)) revert Unhealthy();
        IERC20(p.collateralToken).safeTransfer(receiver, assets);
    }

    function borrowAssets(IMorphoBlueMarket.MarketParams calldata p, address user) external view returns (uint256) {
        bytes32 id = _id(p);
        Market memory m = market[id];
        return uint256(position[id][user].borrowShares).toAssetsUp(m.totalBorrowAssets, m.totalBorrowShares);
    }

    function _isHealthy(IMorphoBlueMarket.MarketParams calldata p, bytes32 id, address user)
        internal
        view
        returns (bool)
    {
        Position memory pos = position[id][user];
        if (pos.borrowShares == 0) return true;
        Market memory m = market[id];
        uint256 borrowed = uint256(pos.borrowShares).toAssetsUp(m.totalBorrowAssets, m.totalBorrowShares);
        uint256 maxBorrow =
            uint256(pos.collateral).mulDivDown(IOracle(p.oracle).price(), ORACLE_PRICE_SCALE).wMulDown(p.lltv);
        return maxBorrow >= borrowed;
    }

    function _id(IMorphoBlueMarket.MarketParams calldata p) internal pure returns (bytes32) {
        return keccak256(abi.encode(p));
    }
}

/// @notice Prices one USD3 share (6 decimals) in USDC (6 decimals) at NAV, scaled 1e36, like the live market's
/// MetaMorpho vault oracle with USD3 as its base vault and no feeds.
contract MockUsd3NavOracle is IOracle {
    IUSD3 public immutable usd3;

    constructor(address usd3_) {
        usd3 = IUSD3(usd3_);
    }

    function price() external view returns (uint256) {
        return usd3.convertToAssets(1e6) * 1e30;
    }
}
