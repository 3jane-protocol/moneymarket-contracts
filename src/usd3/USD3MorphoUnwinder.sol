// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SharesMathLib} from "../libraries/SharesMathLib.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IMorphoBlueMarket} from "./interfaces/IMorphoBlueMarket.sol";
import {IUSD3MorphoUnwinder} from "./interfaces/IUSD3MorphoUnwinder.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";

/// @title USD3MorphoUnwinder
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3MorphoUnwinder`.
/// @dev Non-upgradeable, no owner. A looper's Morpho Blue authorization of this contract would also allow borrowing on
/// their behalf; the code here only ever repays, then withdraws collateral, on the one configured market, and only when
/// the auction calls.
///
/// The auction is upgradeable, so what a looper relies on is enforced here rather than by the auction's logic: every
/// `deliver` pulls a payout of at least the NAV of the shares less `maxDiscountBps`, puts all of it into the looper's
/// debt and then the looper's wallet, and withdraws only those shares. Whatever the auction's logic becomes, it cannot
/// take a looper's collateral for less than that floor, but it does choose which authorized looper sells, how many
/// shares and when. NAV is read from the USD3 fixed at construction. `maxDiscountBps` must be at least the deepest
/// discount the auction fills for loopers on this market; a claim at a deeper discount reverts with `PriceBelowFloor`.
///
/// Health: repaying `s * NAV * (1 - d)` before withdrawing `s` collateral changes Morpho's health slack by
/// `s * NAV * ((1 - d) - lltv)` when the oracle prices USD3 at NAV, which is non-negative for `d < 1 - lltv`. The
/// constructor requires `maxDiscountBps` below `1 - lltv`, so a sale from a healthy position leaves it healthy; Morpho
/// reverts the withdrawal otherwise.
contract USD3MorphoUnwinder is IUSD3MorphoUnwinder {
    using SafeERC20 for IERC20;
    using SharesMathLib for uint256;

    uint256 internal constant BPS = 10_000;

    address public immutable auction;
    IMorphoBlueMarket internal immutable MORPHO;
    IERC20 internal immutable USDC;
    address internal immutable USD3;
    address internal immutable ORACLE;
    address internal immutable IRM;
    uint256 internal immutable LLTV;
    bytes32 public immutable marketId;
    uint16 public immutable maxDiscountBps;

    /// @param auction_ The redemption auction proxy; the only caller of `deliver`.
    /// @param market The Morpho Blue market loopers borrow on: the auction's USD3 as collateral, its USDC as loan.
    /// @param maxDiscountBps_ Deepest discount to NAV accepted; nonzero, and `maxDiscountBps_ + lltv` must be below
    /// 100%.
    constructor(
        address auction_,
        address morpho_,
        IMorphoBlueMarket.MarketParams memory market,
        uint16 maxDiscountBps_
    ) {
        if (auction_ == address(0) || morpho_ == address(0)) revert ZeroAddress();
        IUSD3RedemptionAuction a = IUSD3RedemptionAuction(auction_);
        if (market.collateralToken != address(a.usd3()) || market.loanToken != address(a.usdc())) {
            revert InvalidMarket();
        }
        if (maxDiscountBps_ == 0 || uint256(maxDiscountBps_) * 1e14 + market.lltv >= 1e18) revert InvalidDiscount();
        auction = auction_;
        MORPHO = IMorphoBlueMarket(morpho_);
        USDC = IERC20(market.loanToken);
        USD3 = market.collateralToken;
        ORACLE = market.oracle;
        IRM = market.irm;
        LLTV = market.lltv;
        marketId = keccak256(abi.encode(market));
        maxDiscountBps = maxDiscountBps_;
    }

    /// @inheritdoc IRedemptionSource
    function deliver(address looper, uint256 shares, uint256 payout) external {
        if (msg.sender != auction) revert NotAuction();
        if (payout < IUSD3(USD3).convertToAssets(shares) * (BPS - maxDiscountBps) / BPS) revert PriceBelowFloor();
        USDC.safeTransferFrom(msg.sender, address(this), payout);

        IMorphoBlueMarket.MarketParams memory params = marketParams();
        MORPHO.accrueInterest(params);
        (, uint128 borrowShares,) = MORPHO.position(marketId, looper);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO.market(marketId);
        uint256 debt = uint256(borrowShares).toAssetsUp(totalBorrowAssets, totalBorrowShares);

        uint256 debtRepaid;
        if (debt > 0 && payout > 0) {
            USDC.forceApprove(address(MORPHO), payout);
            (debtRepaid,) = payout >= debt
                ? MORPHO.repay(params, 0, borrowShares, looper, "")
                : MORPHO.repay(params, payout, 0, looper, "");
            USDC.forceApprove(address(MORPHO), 0);
        }
        MORPHO.withdrawCollateral(params, shares, looper, msg.sender);
        if (payout > debtRepaid) USDC.safeTransfer(looper, payout - debtRepaid);
        emit Unwound(looper, shares, payout, debtRepaid);
    }

    /// @inheritdoc IUSD3MorphoUnwinder
    function morpho() external view returns (address) {
        return address(MORPHO);
    }

    /// @inheritdoc IUSD3MorphoUnwinder
    function marketParams() public view returns (IMorphoBlueMarket.MarketParams memory) {
        return IMorphoBlueMarket.MarketParams(address(USDC), USD3, ORACLE, IRM, LLTV);
    }
}
