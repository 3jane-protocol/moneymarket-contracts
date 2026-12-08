// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title DeployUpgradeTimelock7d
/// @notice Recreates the 7-day upgrade timelock on Base at its Ethereum address: the same CREATE2 deployer, salt and
/// initcode as on Ethereum. Run with `FOUNDRY_CBOR_METADATA=false`. Any account may send it, except the original
/// deployer before the 24-hour timelock exists. The result has the deploy-time roles (executors: Safe and deployer).
contract DeployUpgradeTimelock7d is BaseGovernanceTimelocks {
    function run() external returns (address timelock) {
        _requireBase();
        // A deployer transaction would spend the nonce the 24-hour timelock's address depends on.
        require(
            msg.sender != ORIGINAL_DEPLOYER || PARAMETERS_TIMELOCK_24H.code.length > 0,
            "send from another account until the 24h timelock exists"
        );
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

        vm.startBroadcast();
        (bool ok, bytes memory ret) = CREATE2_DEPLOYER.call(abi.encodePacked(UPGRADE_SALT, initcode));
        vm.stopBroadcast();
        require(ok && ret.length == 20, "CREATE2 deploy failed");
        timelock = address(bytes20(ret));
        require(timelock == UPGRADE_TIMELOCK_7D, "deployed at unexpected address");

        _verifyUpgradeTimelockAsDeployed();
        console2.log("UpgradeTimelock7d:", timelock);
    }
}
