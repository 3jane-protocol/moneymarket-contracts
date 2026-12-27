// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title DeployUSD3Implementation
 * @notice Deploy the USD3 implementation that adds the ring-fence bypass list, through the deterministic CREATE2
 *         factory. Its address follows from the bytecode, so the later scripts derive it rather than take it as input.
 * @dev Usage:
 *      FOUNDRY_PROFILE=script forge script script/deploy/upgrade/ring-fence-bypass/01_DeployUSD3Implementation.s.sol \
 *        --rpc-url mainnet --broadcast --verify
 */
contract DeployUSD3Implementation is Script, RingFenceBypassUpgradeBase {
    function run() external returns (address impl) {
        require(block.chainid == 1, "mainnet only");
        impl = _usd3Impl();

        if (impl.code.length == 0) {
            vm.startBroadcast();
            address deployed = address(new USD3{salt: USD3_IMPL_SALT}());
            vm.stopBroadcast();
            require(deployed == impl, "CREATE2 address mismatch");
        } else {
            console2.log("Implementation already deployed");
        }

        console2.log("USD3 implementation:", impl);
        console2.log("Runtime size (bytes):", impl.code.length);
        console2.log("Runtime code hash:", vm.toString(impl.codehash));
        console2.log("Next: 02_GenerateSafeBundles.s.sol");
    }
}
