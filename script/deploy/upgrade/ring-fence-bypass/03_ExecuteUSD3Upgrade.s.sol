// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {SafeHelper} from "../../../utils/SafeHelper.sol";
import {IRingFenceBypassUSD3, RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title ExecuteUSD3Upgrade
 * @notice Execute the scheduled USD3 ring-fence bypass upgrade on the 7d timelock through the Main Safe, once ready.
 * @dev Usage:
 *      FOUNDRY_PROFILE=script WALLET_TYPE=local SAFE_PROPOSER_PRIVATE_KEY=<private-key> forge script \
 *        script/deploy/upgrade/ring-fence-bypass/03_ExecuteUSD3Upgrade.s.sol --sig "run(bool)" false --rpc-url mainnet
 *      `--sig "checkStatus()"` reads the operation state; `--sig "verify()"` checks the upgrade landed.
 */
contract ExecuteUSD3Upgrade is Script, SafeHelper, RingFenceBypassUpgradeBase {
    function run(bool send) external isBatch(SAFE_ADDRESS) isTimelock(UPGRADE_TIMELOCK_7D) {
        _requireUpgradeTopology();
        _requireImplDeployed();

        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _upgradeOperation();
        bytes32 operationId = calculateBatchOperationId(targets, values, datas, predecessor, salt);

        console2.log("=== Execute USD3 ring-fence bypass upgrade (7d timelock) ===");
        console2.log("Operation ID:", vm.toString(operationId));
        logOperationState(UPGRADE_TIMELOCK_7D, operationId);
        requireOperationReady(UPGRADE_TIMELOCK_7D, operationId);

        addToBatch(UPGRADE_TIMELOCK_7D, encodeExecuteBatch(targets, values, datas, predecessor, salt));
        executeBatch(send);
        console2.log(send ? "Proposed to the Safe" : "Simulation only, nothing sent");
        console2.log("After execution run --sig \"verify()\", then 04_ScheduleRingFenceBypass.s.sol.");
    }

    function run() external {
        this.run(false);
    }

    function checkStatus() external view {
        console2.log("New implementation:", _usd3Impl());
        logOperationState(UPGRADE_TIMELOCK_7D, _upgradeOperationId());
    }

    function verify() external view {
        require(_upgraded(), "USD3 implementation slot does not match");
        require(!IRingFenceBypassUSD3(USD3_PROXY).ringFenceBypass(address(0)), "ringFenceBypass read failed");
        console2.log("PASS: USD3 runs", _usd3Impl());
        console2.log("PASS: ringFenceBypass() is live");
    }
}
