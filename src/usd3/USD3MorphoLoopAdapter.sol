// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SharesMathLib} from "../libraries/SharesMathLib.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IMorphoBlueMarket} from "./interfaces/IMorphoBlueMarket.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";
import {IUSD3MorphoLoopAdapter} from "./interfaces/IUSD3MorphoLoopAdapter.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";

/// @title USD3MorphoLoopAdapter
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3MorphoLoopAdapter`.
/// @dev Non-upgradeable, with no owner. A holder's Morpho Blue authorization of this adapter would also allow borrowing
/// on their behalf; the code here only ever repays, then withdraws the sold collateral, on the one configured market.
/// The auction is upgradeable, so the adapter enforces the sale price itself: `deliver` rejects a payout below NAV less
/// `maxDiscountBps`, and pays the payout into the debt and the holder directly.
///
/// Health: repaying `s * NAV * (1 - d)` before withdrawing `s` collateral changes Morpho's health slack by
/// `s * NAV * ((1 - d) - lltv)` when the oracle prices USD3 at NAV, which is non-negative for `d < 1 - lltv`. A sale
/// from a healthy position therefore leaves it healthy; Morpho reverts the withdrawal otherwise.
contract USD3MorphoLoopAdapter is IUSD3MorphoLoopAdapter {
    using SafeERC20 for IERC20;
    using SharesMathLib for uint256;

    uint256 internal constant BPS = 10_000;

    IMorphoBlueMarket internal immutable MORPHO;
    address internal immutable AUCTION;
    IERC20 internal immutable USD3;
    IERC20 internal immutable USDC;
    address internal immutable ORACLE;
    address internal immutable IRM;
    uint256 internal immutable LLTV;
    bytes32 internal immutable MARKET_ID;
    uint16 internal immutable MAX_DISCOUNT_BPS;

    /// @param morpho_ The canonical Morpho Blue singleton.
    /// @param auction_ The redemption auction proxy; the only caller of `deliver`.
    /// @param params The market: USD3 collateral, USDC loan.
    /// @param maxDiscountBps_ Deepest discount accepted; must leave `maxDiscountBps_ + lltv` below 100%.
    constructor(
        address morpho_,
        address auction_,
        IMorphoBlueMarket.MarketParams memory params,
        uint16 maxDiscountBps_
    ) {
        if (morpho_ == address(0) || auction_ == address(0)) revert ZeroAddress();
        IUSD3RedemptionAuction a = IUSD3RedemptionAuction(auction_);
        if (params.collateralToken != a.usd3() || params.loanToken != a.usdc()) revert InvalidMarket();
        if (maxDiscountBps_ == 0 || uint256(maxDiscountBps_) * 1e14 + params.lltv >= 1e18) revert InvalidDiscount();

        MORPHO = IMorphoBlueMarket(morpho_);
        AUCTION = auction_;
        USD3 = IERC20(params.collateralToken);
        USDC = IERC20(params.loanToken);
        ORACLE = params.oracle;
        IRM = params.irm;
        LLTV = params.lltv;
        MARKET_ID = keccak256(abi.encode(params));
        MAX_DISCOUNT_BPS = maxDiscountBps_;
    }

    /// @inheritdoc IRedemptionSource
    function deliver(address looper, uint256 shares, uint256 usdcIn, bytes calldata auth) external {
        if (msg.sender != AUCTION) revert NotAuction();
        if (usdcIn < IUSD3(address(USD3)).convertToAssets(shares) * (BPS - MAX_DISCOUNT_BPS) / BPS) {
            revert PriceBelowFloor();
        }
        if (auth.length != 0) _authorize(looper, auth);
        USDC.safeTransferFrom(msg.sender, address(this), usdcIn);

        IMorphoBlueMarket.MarketParams memory params = marketParams();
        MORPHO.accrueInterest(params);
        (, uint128 borrowShares,) = MORPHO.position(MARKET_ID, looper);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO.market(MARKET_ID);
        uint256 debt = uint256(borrowShares).toAssetsUp(totalBorrowAssets, totalBorrowShares);

        uint256 debtRepaid;
        if (debt > 0) {
            USDC.forceApprove(address(MORPHO), usdcIn);
            // Clear the whole debt by shares when the payout covers it, so no dust share is left behind.
            (debtRepaid,) = usdcIn >= debt
                ? MORPHO.repay(params, 0, borrowShares, looper, "")
                : MORPHO.repay(params, usdcIn, 0, looper, "");
            USDC.forceApprove(address(MORPHO), 0);
        }

        MORPHO.withdrawCollateral(params, shares, looper, msg.sender);

        uint256 rest = usdcIn - debtRepaid;
        if (rest > 0) USDC.safeTransfer(looper, rest);
        emit Unwound(looper, shares, usdcIn, debtRepaid, rest);
    }

    function morpho() external view returns (address) {
        return address(MORPHO);
    }

    function auction() external view returns (address) {
        return AUCTION;
    }

    function marketId() external view returns (bytes32) {
        return MARKET_ID;
    }

    function marketParams() public view returns (IMorphoBlueMarket.MarketParams memory) {
        return IMorphoBlueMarket.MarketParams({
            loanToken: address(USDC), collateralToken: address(USD3), oracle: ORACLE, irm: IRM, lltv: LLTV
        });
    }

    function maxDiscountBps() external view returns (uint16) {
        return MAX_DISCOUNT_BPS;
    }

    /// @dev Submits the looper's signed Morpho authorization of this adapter. One that is for someone else or another
    /// address is ignored, and a failed submission (for example someone submitted it first) is tolerated; Morpho
    /// rejects the collateral withdrawal if the adapter ends up unauthorized.
    function _authorize(address looper, bytes calldata auth) internal {
        (IMorphoBlueMarket.Authorization memory authorization, IMorphoBlueMarket.Signature memory signature) =
            abi.decode(auth, (IMorphoBlueMarket.Authorization, IMorphoBlueMarket.Signature));
        if (authorization.authorizer != looper || authorization.authorized != address(this)) return;
        try MORPHO.setAuthorizationWithSig(authorization, signature) {} catch {}
    }
}
