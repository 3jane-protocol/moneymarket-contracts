// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {IAccessControl} from "../../../lib/openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title PrintUpgradeTimelockExecutorGrant
/// @notice Prints the Safe calls that grant SIGNER_EXECUTOR the executor role on the Base 7-day timelock, the last
/// step to match Ethereum. Sends nothing: the Safe submits `schedule`, waits 7 days, then submits `execute`.
contract PrintUpgradeTimelockExecutorGrant is BaseGovernanceTimelocks {
    bytes32 internal constant SALT = keccak256("3jane base 7d: grant signer executor");

    function grantCall() public pure returns (bytes memory) {
        return abi.encodeCall(IAccessControl.grantRole, (EXECUTOR_ROLE, SIGNER_EXECUTOR));
    }

    function scheduleCalldata() public pure returns (bytes memory) {
        return abi.encodeCall(
            TimelockController.schedule, (UPGRADE_TIMELOCK_7D, 0, grantCall(), bytes32(0), SALT, UPGRADE_DELAY)
        );
    }

    function executeCalldata() public pure returns (bytes memory) {
        return abi.encodeCall(TimelockController.execute, (UPGRADE_TIMELOCK_7D, 0, grantCall(), bytes32(0), SALT));
    }

    function run() external view {
        _requireBase();
        TimelockController t = TimelockController(payable(UPGRADE_TIMELOCK_7D));
        bytes32 id = t.hashOperation(UPGRADE_TIMELOCK_7D, 0, grantCall(), bytes32(0), SALT);
        console2.log("Safe tx target (both calls):", UPGRADE_TIMELOCK_7D);
        console2.log("1. schedule calldata:");
        console2.logBytes(scheduleCalldata());
        console2.log("2. execute calldata (after 7 days):");
        console2.logBytes(executeCalldata());
        console2.log("operation id:");
        console2.logBytes32(id);
        console2.log("state (0 unset, 1 waiting, 2 ready, 3 done):", uint8(t.getOperationState(id)));
    }
}
