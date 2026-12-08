// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Test} from "forge-std/Test.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";
import {DeployParametersTimelock24h} from "../../../script/deploy/governance/DeployParametersTimelock24h.s.sol";

/// @notice Rehearses the 24-hour timelock on a Base fork. Default profile (CBOR metadata on), as on Ethereum.
/// @dev Skipped unless BASE_RPC_URL is set. Run with `yarn test:forge:fork:base-governance`.
contract BaseParametersTimelock24hForkTest is Test, BaseGovernanceTimelocks {
    uint256 internal constant FORK_BLOCK = 67_787_907;

    function setUp() public {
        string memory rpcUrl = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpcUrl, FORK_BLOCK);
        assertEq(PARAMETERS_TIMELOCK_24H.code.length, 0, "24h already on Base at fork block");
    }

    function test_deploy24h_atNonce153_matchesEthereum() public {
        vm.setNonce(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE);
        address timelock = new DeployParametersTimelock24h().run();
        assertEq(timelock, PARAMETERS_TIMELOCK_24H);
        assertEq(timelock.codehash, PARAMETERS_RUNTIME_CODEHASH);
        assertEq(vm.getNonce(ORIGINAL_DEPLOYER), PARAMETERS_TIMELOCK_NONCE + 1);
        assertTrue(TimelockController(payable(timelock)).hasRole(EXECUTOR_ROLE, SIGNER_EXECUTOR));
    }

    function test_deploy24h_refusesWrongNonce() public {
        DeployParametersTimelock24h script = new DeployParametersTimelock24h();
        vm.setNonce(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE - 1);
        vm.expectRevert("deployer nonce must be 153");
        script.run();
    }
}
