// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IOracle} from "../interfaces/IOracle.sol";
import {MathLib} from "../libraries/MathLib.sol";
import {SharesMathLib} from "../libraries/SharesMathLib.sol";
import {IUSD3} from "./interfaces/IUSD3.sol";
import {IMorphoBlueMarket} from "./interfaces/IMorphoBlueMarket.sol";
import {IUSD3MorphoLoopAdapter} from "./interfaces/IUSD3MorphoLoopAdapter.sol";
import {IRedemptionSource} from "./interfaces/IRedemptionSource.sol";
import {IUSD3RedemptionAuction} from "./interfaces/IUSD3RedemptionAuction.sol";

/// @title USD3MorphoLoopAdapter
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice See `IUSD3MorphoLoopAdapter`.
/// @dev Non-upgradeable, with no owner. Holders grant it a Morpho Blue authorization, which would also allow borrowing
/// and withdrawals on their behalf; the code here only ever repays, then withdraws the sold collateral, and only for
/// the configured market, so the authorization cannot be used to borrow.
///
/// The auction is upgradeable, so the adapter does not rely on it for the sale price: `deliver` rejects any call that
/// pays less than NAV less `maxDiscountBps` for the shares, and pays the proceeds to the debt and the holder itself.
///
/// Health: Morpho Blue requires `collateral * price / 1e36 * lltv >= debt` after `withdrawCollateral`. Repaying the
/// proceeds `s * NAV * (1 - d)` before withdrawing `s` collateral moves that slack by `s * NAV * ((1 - d) - lltv)`
/// when the oracle prices USD3 at NAV, which is non-negative whenever `d < 1 - lltv`. `maxDiscountBps` is held below
/// `1 - lltv`, so a sale from a healthy position leaves it healthy; `deliverable` still checks the actual numbers
/// before and after and returns zero when either fails.
contract USD3MorphoLoopAdapter is IUSD3MorphoLoopAdapter {
    using SafeERC20 for IERC20;
    using MathLib for uint256;
    using SharesMathLib for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant ORACLE_PRICE_SCALE = 1e36;

    IMorphoBlueMarket internal immutable MORPHO;
    address internal immutable AUCTION;
    IERC20 internal immutable USD3;
    IERC20 internal immutable USDC;
    address internal immutable ORACLE;
    address internal immutable IRM;
    uint256 internal immutable LLTV;
    bytes32 internal immutable MARKET_ID;
    uint16 internal immutable MAX_DISCOUNT_BPS;

    mapping(address looper => uint256) internal _owedUsdc;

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
        if (morpho_ == address(0) || auction_ == address(0) || params.oracle == address(0)) {
            revert ZeroAddress();
        }
        IUSD3RedemptionAuction auction_i = IUSD3RedemptionAuction(auction_);
        if (params.collateralToken != auction_i.usd3() || params.loanToken != auction_i.usdc()) revert InvalidMarket();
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
    /// @dev Accrues the market's interest so `deliverable` reads current debt.
    function prepare() external {
        MORPHO.accrueInterest(marketParams());
    }

    /// @inheritdoc IRedemptionSource
    /// @dev Repays `looper`'s debt from `usdcIn`, withdraws `shares` of their collateral to the auction and pays them
    /// what is left of `usdcIn`.
    function deliver(address looper, uint256 shares, uint256 usdcIn) external {
        if (msg.sender != AUCTION) revert NotAuction();
        if (usdcIn < _proceeds(shares, MAX_DISCOUNT_BPS)) revert PriceBelowFloor();
        USDC.safeTransferFrom(msg.sender, address(this), usdcIn);

        IMorphoBlueMarket.MarketParams memory params = marketParams();
        MORPHO.accrueInterest(params);
        (, uint128 borrowShares,) = MORPHO.position(MARKET_ID, looper);
        uint256 debt = _debt(borrowShares);

        uint256 debtRepaid;
        if (debt > 0) {
            USDC.forceApprove(address(MORPHO), usdcIn);
            // Clear the whole debt by shares when the proceeds cover it, so no dust share is left behind.
            (debtRepaid,) = usdcIn >= debt
                ? MORPHO.repay(params, 0, borrowShares, looper, "")
                : MORPHO.repay(params, usdcIn, 0, looper, "");
            USDC.forceApprove(address(MORPHO), 0);
        }

        MORPHO.withdrawCollateral(params, shares, looper, msg.sender);

        uint256 rest = usdcIn - debtRepaid;
        if (rest > 0 && !USDC.trySafeTransfer(looper, rest)) {
            _owedUsdc[looper] += rest;
            emit PayoutDeferred(looper, rest);
        }
        emit Unwound(looper, shares, usdcIn, debtRepaid, rest);
    }

    /// @inheritdoc IUSD3MorphoLoopAdapter
    function withdrawOwed(address to) external {
        if (to == address(0)) revert ZeroAddress();
        uint256 amount = _owedUsdc[msg.sender];
        _owedUsdc[msg.sender] = 0;
        USDC.safeTransfer(to, amount);
        emit OwedWithdrawn(msg.sender, to, amount);
    }

    /*//////////////////////////////////////////////////////////////
                                 VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IRedemptionSource
    /// @dev Zero unless the adapter is authorized, the discount is within `maxDiscountBps` and the position is healthy
    /// both before and after the sale. Reads debt as of the market's last accrual (see `prepare`).
    function deliverable(address looper, uint256 shares, uint16 discountBps) external view returns (uint256) {
        if (discountBps > MAX_DISCOUNT_BPS || !MORPHO.isAuthorized(looper, address(this))) return 0;
        (, uint128 borrowShares, uint128 collateral) = MORPHO.position(MARKET_ID, looper);
        uint256 sold = shares < collateral ? shares : collateral;
        if (sold == 0) return 0;

        uint256 debt = _debt(borrowShares);
        uint256 price = IOracle(ORACLE).price();
        if (!_healthy(collateral, debt, price)) return 0;
        uint256 repaid = _proceeds(sold, discountBps);
        if (!_healthy(collateral - sold, debt > repaid ? debt - repaid : 0, price)) return 0;
        return sold;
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

    function owedUsdc(address looper) external view returns (uint256) {
        return _owedUsdc[looper];
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNAL
    //////////////////////////////////////////////////////////////*/

    /// @dev Debt as Morpho Blue measures it for health: borrow shares rounded up to assets.
    function _debt(uint256 borrowShares) internal view returns (uint256) {
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = MORPHO.market(MARKET_ID);
        return borrowShares.toAssetsUp(totalBorrowAssets, totalBorrowShares);
    }

    /// @dev Morpho Blue's health check.
    function _healthy(uint256 collateral, uint256 debt, uint256 price) internal view returns (bool) {
        return collateral.mulDivDown(price, ORACLE_PRICE_SCALE).wMulDown(LLTV) >= debt;
    }

    function _proceeds(uint256 shares, uint16 discountBps) internal view returns (uint256) {
        return IUSD3(address(USD3)).convertToAssets(shares) * (BPS - discountBps) / BPS;
    }
}
