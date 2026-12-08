// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title DeployUpgradeTimelock7d
/// @notice Recreates the 7-day upgrade timelock on Base at its Ethereum address (same CREATE2 deployer, salt and
/// initcode), then has the original deployer renounce the executor role it is created with, as Ethereum did in block
/// 26511251. Run with `FOUNDRY_CBOR_METADATA=false`, from the original deployer, after `DeployParametersTimelock24h`.
contract DeployUpgradeTimelock7d is BaseGovernanceTimelocks {
    function run() external returns (address timelock) {
        _requireBase();
        // The deployer's transactions here must not take nonce 153 from the 24-hour timelock.
        require(PARAMETERS_TIMELOCK_24H.code.length > 0, "deploy the 24h timelock first");
        require(CREATE2_DEPLOYER.code.length > 0, "CREATE2 deployer missing");
        require(UPGRADE_TIMELOCK_7D.code.length == 0, "7d timelock already deployed");

        bytes memory initcode = _upgradeInitcode();
        require(
            keccak256(initcode) == UPGRADE_INITCODE_HASH, "initcode differs from Ethereum: FOUNDRY_CBOR_METADATA=false"
        );
        require(
            vm.computeCreate2Address(UPGRADE_SALT, keccak256(initcode), CREATE2_DEPLOYER) == UPGRADE_TIMELOCK_7D,
            "7d address prediction mismatch"
        );

        vm.startBroadcast(ORIGINAL_DEPLOYER);
        (bool ok, bytes memory ret) = CREATE2_DEPLOYER.call(abi.encodePacked(UPGRADE_SALT, initcode));
        require(ok && ret.length == 20, "CREATE2 deploy failed");
        timelock = address(bytes20(ret));
        require(timelock == UPGRADE_TIMELOCK_7D, "deployed at unexpected address");
        TimelockController(payable(timelock)).renounceRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER);
        vm.stopBroadcast();

        _verifyUpgradeTimelock();
        console2.log("UpgradeTimelock7d:", timelock);
    }
}
