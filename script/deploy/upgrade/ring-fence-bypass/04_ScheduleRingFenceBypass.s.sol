// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {
    ITransparentUpgradeableProxy,
    ProxyAdmin
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {SafeHelper} from "../../../utils/SafeHelper.sol";
import {RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title ScheduleRingFenceBypass
 * @notice Schedule `setRingFenceBypass(AUCTION_PROXY, true)` and `setRingFenceBypass(BUYBACK_PROXY, true)` on the 24h
 *         timelock through the Main Safe. Can be scheduled while the USD3 upgrade is still pending; it can only execute
 *         after the upgrade, since the function does not exist before it.
 * @dev Set AUCTION_PROXY and BUYBACK_PROXY in RingFenceBypassUpgradeBase first. Usage:
 *      FOUNDRY_PROFILE=script WALLET_TYPE=local SAFE_PROPOSER_PRIVATE_KEY=<private-key> forge script \
 *        script/deploy/upgrade/ring-fence-bypass/04_ScheduleRingFenceBypass.s.sol --sig "run(bool)" false \
 *        --rpc-url mainnet
 */
contract ScheduleRingFenceBypass is Script, SafeHelper, RingFenceBypassUpgradeBase {
    function run(bool send) external isBatch(SAFE_ADDRESS) isTimelock(TIMELOCK_24H) {
        _requireListingTopology();
        _requireImplDeployed();

        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _listingOperation();
        bytes32 operationId = calculateBatchOperationId(targets, values, datas, predecessor, salt);

        console2.log("=== Schedule ring-fence bypass listing (24h timelock) ===");
        console2.log("Auction proxy:", AUCTION_PROXY);
        console2.log("Buyback proxy:", BUYBACK_PROXY);
        console2.log("Operation ID:", vm.toString(operationId));
        console2.log("Send to Safe:", send);

        if (isOperation(TIMELOCK_24H, operationId)) {
            logOperationState(TIMELOCK_24H, operationId);
            console2.log("Already scheduled. Use 05_ExecuteRingFenceBypass.s.sol.");
            return;
        }

        // Simulate against the upgraded USD3 even while the upgrade is pending; this local upgrade is not broadcast.
        if (!_upgraded()) {
            vm.prank(UPGRADE_TIMELOCK_7D);
            ProxyAdmin(PROXY_ADMIN).upgradeAndCall(ITransparentUpgradeableProxy(USD3_PROXY), _usd3Impl(), bytes(""));
            console2.log("USD3 upgrade still pending: simulating on a locally upgraded USD3");
        }
        simulateExecution(TIMELOCK_24H, targets, values, datas);
        addToBatch(
            TIMELOCK_24H, encodeScheduleBatch(targets, values, datas, predecessor, salt, getMinDelay(TIMELOCK_24H))
        );
        executeBatch(send);
        console2.log(send ? "Proposed to the Safe" : "Simulation only, nothing sent");
        console2.log("Executable 24h after scheduling, and only once the USD3 upgrade has executed.");
    }

    function run() external {
        this.run(false);
    }
}
