// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {DeployUSD3RedemptionAuction} from "./DeployUSD3RedemptionAuction.s.sol";

/// @title RedeployUSD3RedemptionAuction
/// @notice Redeploys the USD3RedemptionAuction proxy and its USD3MorphoUnwinder with the same configuration as
/// `DeployUSD3RedemptionAuction`, except idle USDC: the SEAL Safe is the operator and `withdrawIdle` sends to the Main
/// Safe. Replaces the auction at 0xeaA92AB3Ffdfa7fC6F191fFa78633B1dd8020c01 and the unwinder at
/// 0xdDEDE6b971FBABB5Dc08012Af49a2511eA48Ff9c.
/// @dev forge script script/deploy/usd3/RedeployUSD3RedemptionAuction.s.sol --rpc-url $ETH_RPC_URL --broadcast --verify
contract RedeployUSD3RedemptionAuction is DeployUSD3RedemptionAuction {
    address internal constant MAIN_SAFE = 0x33333333Bd7045F1A601A1E289D7AB21036fB5EF;

    function _operator() internal pure override returns (address) {
        return SEAL_SAFE;
    }

    function _idleRecipient() internal pure override returns (address) {
        return MAIN_SAFE;
    }
}
