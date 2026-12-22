// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {SafeHelper} from "../../../utils/SafeHelper.sol";
import {RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title ScheduleUSD3Upgrade
 * @notice Schedule `ProxyAdmin.upgradeAndCall(USD3, impl, "")` on the 7d timelock through the Main Safe. The new
 *         implementation appends `ringFenceBypass` from the storage gap and needs no reinitializer.
 * @dev Usage:
 *      FOUNDRY_PROFILE=script WALLET_TYPE=local SAFE_PROPOSER_PRIVATE_KEY=<private-key> forge script \
 *        script/deploy/upgrade/ring-fence-bypass/02_ScheduleUSD3Upgrade.s.sol --sig "run(bool)" false --rpc-url mainnet
 *      Use WALLET_TYPE=account with SAFE_PROPOSER_ACCOUNT, or WALLET_TYPE=ledger with MNEMONIC_INDEX, instead.
 */
contract ScheduleUSD3Upgrade is Script, SafeHelper, RingFenceBypassUpgradeBase {
    function run(bool send) external isBatch(SAFE_ADDRESS) isTimelock(UPGRADE_TIMELOCK_7D) {
        _requireUpgradeTopology();
        address impl = _requireImplDeployed();

        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _upgradeOperation();
        bytes32 operationId = calculateBatchOperationId(targets, values, datas, predecessor, salt);

        console2.log("=== Schedule USD3 ring-fence bypass upgrade (7d timelock) ===");
        console2.log("USD3 proxy:", USD3_PROXY);
        console2.log("ProxyAdmin:", PROXY_ADMIN);
        console2.log("New implementation:", impl);
        console2.log("Operation ID:", vm.toString(operationId));
        console2.log("Send to Safe:", send);

        if (isOperation(UPGRADE_TIMELOCK_7D, operationId)) {
            logOperationState(UPGRADE_TIMELOCK_7D, operationId);
            console2.log("Already scheduled. Use 03_ExecuteUSD3Upgrade.s.sol.");
            return;
        }

        simulateExecution(UPGRADE_TIMELOCK_7D, targets, values, datas);
        addToBatch(
            UPGRADE_TIMELOCK_7D,
            encodeScheduleBatch(targets, values, datas, predecessor, salt, getMinDelay(UPGRADE_TIMELOCK_7D))
        );
        executeBatch(send);
        console2.log(send ? "Proposed to the Safe" : "Simulation only, nothing sent");
        console2.log("Executable 7 days after the Safe executes the schedule.");
    }

    function run() external {
        this.run(false);
    }
}
