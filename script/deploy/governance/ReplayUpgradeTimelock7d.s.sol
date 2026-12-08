// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title ReplayUpgradeTimelock7d
/// @notice Recreates the 7-day upgrade timelock on Base at its Ethereum address by replaying its original CREATE2
/// deployment verbatim. Anyone may send it; the result is the deploy-time role state (executors: Safe and the original
/// deployer), which `RenounceDeployerExecutor7d` and a Safe-scheduled grant then bring in line with Ethereum.
contract ReplayUpgradeTimelock7d is BaseGovernanceTimelocks {
    function run() external returns (address timelock) {
        _requireBase();
        // Sending from the original deployer would spend the nonce the 24-hour timelock's address depends on.
        require(
            msg.sender != ORIGINAL_DEPLOYER || PARAMETERS_TIMELOCK_24H.code.length > 0,
            "send from another account until the 24h timelock exists"
        );
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer missing");
        require(UPGRADE_TIMELOCK_7D.code.length == 0, "7d timelock already deployed");

        bytes memory data = _upgradeCreate2Calldata();
        require(_predictUpgradeTimelock(data) == UPGRADE_TIMELOCK_7D, "7d address prediction mismatch");

        vm.startBroadcast();
        (bool ok, bytes memory ret) = CREATE2_DEPLOYER.call(data);
        vm.stopBroadcast();
        require(ok && ret.length == 20, "CREATE2 deploy failed");
        timelock = address(bytes20(ret));
        require(timelock == UPGRADE_TIMELOCK_7D, "deployed at unexpected address");

        _verifyUpgradeTimelockAsReplayed();
        console2.log("UpgradeTimelock7d:", timelock);
        console2.log("Next: RenounceDeployerExecutor7d (after the 24h timelock), then Safe grants SIGNER_EXECUTOR");
    }
}
