// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IRedemptionSource} from "../../../../src/usd3/interfaces/IRedemptionSource.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";

/// @notice Redemption source holding its own USD3 inventory, with switchable misbehaviour for testing the auction's
/// fill protocol: deliver honestly, deliver one share short, or re-enter the auction mid-settlement.
contract MockRedemptionSource is IRedemptionSource {
    enum Mode {
        Honest,
        Short,
        Reenter
    }

    IERC20 public immutable usd3;
    IERC20 public immutable usdc;
    Mode public mode;
    uint16 public maxDiscountBps;
    uint256 public prepareCalls;

    constructor(IERC20 usd3_, IERC20 usdc_, uint16 maxDiscountBps_) {
        usd3 = usd3_;
        usdc = usdc_;
        maxDiscountBps = maxDiscountBps_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function prepare() external {
        ++prepareCalls;
    }

    function deliverable(address, uint256 shares, uint16 discountBps) external view returns (uint256) {
        if (discountBps > maxDiscountBps) return 0;
        uint256 held = usd3.balanceOf(address(this));
        return shares < held ? shares : held;
    }

    function deliver(address owner, uint256 shares, uint256 usdcIn) external {
        usdc.transferFrom(msg.sender, owner, usdcIn);
        if (mode == Mode.Reenter) IUSD3RedemptionAuction(msg.sender).cancelBid();
        usd3.transfer(msg.sender, mode == Mode.Short ? shares - 1 : shares);
    }
}
