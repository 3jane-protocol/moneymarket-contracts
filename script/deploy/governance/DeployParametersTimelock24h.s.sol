// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {console2} from "forge-std/Script.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "./BaseGovernanceTimelocks.sol";

/// @title DeployParametersTimelock24h
/// @notice Recreates the 24-hour parameters timelock on Base at its Ethereum address, in its current Ethereum role
/// state. The address is the original deployer's CREATE address at nonce 153, so this must be the deployer's
/// transaction at exactly that nonce; bringing the nonce there is done outside this repository.
contract DeployParametersTimelock24h is BaseGovernanceTimelocks {
    function run() external returns (address timelock) {
        _requireBase();
        require(PARAMETERS_TIMELOCK_24H.code.length == 0, "24h timelock already deployed");
        require(vm.getNonce(ORIGINAL_DEPLOYER) == PARAMETERS_TIMELOCK_NONCE, "deployer nonce must be 153");
        require(
            vm.computeCreateAddress(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE) == PARAMETERS_TIMELOCK_24H,
            "24h address prediction mismatch"
        );
        // Checked before broadcasting: a wrong compiler profile must not burn nonce 153.
        require(
            keccak256(type(TimelockController).runtimeCode) == PARAMETERS_RUNTIME_CODEHASH,
            "compiled runtime differs from Ethereum: use the default profile"
        );

        vm.startBroadcast(ORIGINAL_DEPLOYER);
        timelock =
            address(new TimelockController(PARAMETERS_DELAY, _mainSafeOnly(), _parametersExecutors(), address(0)));
        vm.stopBroadcast();
        require(timelock == PARAMETERS_TIMELOCK_24H, "deployed at unexpected address");

        _verifyParametersTimelock();
        console2.log("ParametersTimelock24h:", timelock);
    }
}
