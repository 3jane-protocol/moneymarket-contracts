// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title RenounceDeployerExecutor7d
/// @notice Removes the original deployer's executor role from the replayed Base 7-day timelock, as Ethereum did in
/// block 26511251. Takes effect immediately; the matching SIGNER_EXECUTOR grant is a Safe-scheduled 7-day operation.
contract RenounceDeployerExecutor7d is BaseGovernanceTimelocks {
    function run() external {
        _requireBase();
        // Renouncing spends a deployer nonce, so it must come after the nonce-153 deployment.
        require(PARAMETERS_TIMELOCK_24H.code.length > 0, "deploy the 24h timelock first");
        require(UPGRADE_TIMELOCK_7D.code.length > 0, "replay the 7d timelock first");
        TimelockController t = TimelockController(payable(UPGRADE_TIMELOCK_7D));
        require(t.hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER), "deployer is not an executor");

        vm.startBroadcast(ORIGINAL_DEPLOYER);
        t.renounceRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER);
        vm.stopBroadcast();

        require(!t.hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER), "renounce failed");
        _verifyUpgradeTimelockAsReplayed();
        console2.log("Deployer executor role renounced on", UPGRADE_TIMELOCK_7D);
    }
}
