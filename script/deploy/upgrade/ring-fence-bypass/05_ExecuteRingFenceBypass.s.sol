// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {SafeHelper} from "../../../utils/SafeHelper.sol";
import {IRingFenceBypassUSD3, RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title ExecuteRingFenceBypass
 * @notice Execute the scheduled ring-fence bypass listing on the 24h timelock through the Main Safe, after the USD3
 *         upgrade has executed.
 * @dev Usage:
 *      FOUNDRY_PROFILE=script WALLET_TYPE=local SAFE_PROPOSER_PRIVATE_KEY=<private-key> forge script \
 *        script/deploy/upgrade/ring-fence-bypass/05_ExecuteRingFenceBypass.s.sol --sig "run(bool)" false \
 *        --rpc-url mainnet
 *      `--sig "checkStatus()"` reads the operation state; `--sig "verify()"` checks both proxies are listed.
 */
contract ExecuteRingFenceBypass is Script, SafeHelper, RingFenceBypassUpgradeBase {
    function run(bool send) external isBatch(SAFE_ADDRESS) isTimelock(TIMELOCK_24H) {
        _requireListingTopology();
        require(_upgraded(), "USD3 upgrade has not executed: run 03_ExecuteUSD3Upgrade first");

        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _listingOperation();
        bytes32 operationId = calculateBatchOperationId(targets, values, datas, predecessor, salt);

        console2.log("=== Execute ring-fence bypass listing (24h timelock) ===");
        console2.log("Operation ID:", vm.toString(operationId));
        logOperationState(TIMELOCK_24H, operationId);
        requireOperationReady(TIMELOCK_24H, operationId);

        addToBatch(TIMELOCK_24H, encodeExecuteBatch(targets, values, datas, predecessor, salt));
        executeBatch(send);
        console2.log(send ? "Proposed to the Safe" : "Simulation only, nothing sent");
        console2.log("After execution run --sig \"verify()\".");
    }

    function run() external {
        this.run(false);
    }

    function checkStatus() external view {
        logOperationState(TIMELOCK_24H, _listingOperationId());
    }

    function verify() external view {
        IRingFenceBypassUSD3 usd3 = IRingFenceBypassUSD3(USD3_PROXY);
        require(usd3.ringFenceBypass(AUCTION_PROXY), "auction not listed");
        require(usd3.ringFenceBypass(BUYBACK_PROXY), "buyback not listed");
        console2.log("PASS: auction and buyback are on the ring-fence bypass list");
    }
}
