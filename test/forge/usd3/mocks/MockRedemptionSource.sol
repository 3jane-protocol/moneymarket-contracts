// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.18;

import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IRedemptionSource} from "../../../../src/usd3/interfaces/IRedemptionSource.sol";

/// @notice Redemption source holding its own USD3 inventory. It forwards the payout to the owner and delivers the
/// shares, or one share short to test the auction's delivery check. It records the last `auth` it was given.
contract MockRedemptionSource is IRedemptionSource {
    IERC20 public immutable usd3;
    IERC20 public immutable usdc;
    bool public short;
    bytes public lastAuth;

    constructor(IERC20 usd3_, IERC20 usdc_) {
        usd3 = usd3_;
        usdc = usdc_;
    }

    function setShort(bool short_) external {
        short = short_;
    }

    function deliver(address owner, uint256 shares, uint256 usdcIn, bytes calldata auth) external {
        lastAuth = auth;
        usdc.transferFrom(msg.sender, owner, usdcIn);
        usd3.transfer(msg.sender, short ? shares - 1 : shares);
    }
}
