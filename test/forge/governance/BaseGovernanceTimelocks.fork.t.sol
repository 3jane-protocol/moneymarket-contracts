// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Test} from "forge-std/Test.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";
import {DeployParametersTimelock24h} from "../../../script/deploy/governance/DeployParametersTimelock24h.s.sol";
import {RenounceDeployerExecutor7d} from "../../../script/deploy/governance/RenounceDeployerExecutor7d.s.sol";
import {ReplayUpgradeTimelock7d} from "../../../script/deploy/governance/ReplayUpgradeTimelock7d.s.sol";

/// @notice Rehearses recreating both Ethereum timelocks on a Base fork at their Ethereum addresses.
/// @dev Skipped unless BASE_RPC_URL is set. Pinned to a Base block before either timelock existed there. Run with
/// `yarn test:forge:fork:base-governance` (default profile, so the 24h runtime compiles as on Ethereum).
contract BaseGovernanceTimelocksForkTest is Test, BaseGovernanceTimelocks {
    uint256 internal constant FORK_BLOCK = 67_787_907;

    function setUp() public {
        string memory rpcUrl = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpcUrl, FORK_BLOCK);
        assertEq(PARAMETERS_TIMELOCK_24H.code.length, 0, "24h already on Base at fork block");
        assertEq(UPGRADE_TIMELOCK_7D.code.length, 0, "7d already on Base at fork block");
    }

    function test_replay7d_landsAtEthereumAddressWithEthereumCode() public {
        address timelock = new ReplayUpgradeTimelock7d().run();
        assertEq(timelock, UPGRADE_TIMELOCK_7D);
        assertEq(timelock.codehash, UPGRADE_RUNTIME_CODEHASH);
        // Deploy-time role state, as on Ethereum before block 26511251.
        assertTrue(TimelockController(payable(timelock)).hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER));
        assertFalse(TimelockController(payable(timelock)).hasRole(EXECUTOR_ROLE, SIGNER_EXECUTOR));
    }

    function test_replay7d_refusesOriginalDeployerBefore24h() public {
        ReplayUpgradeTimelock7d script = new ReplayUpgradeTimelock7d();
        vm.prank(ORIGINAL_DEPLOYER);
        vm.expectRevert("send from another account until the 24h timelock exists");
        script.run();
    }

    function test_deploy24h_atNonce153_matchesEthereum() public {
        vm.setNonce(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE);
        address timelock = new DeployParametersTimelock24h().run();
        assertEq(timelock, PARAMETERS_TIMELOCK_24H);
        assertEq(timelock.codehash, PARAMETERS_RUNTIME_CODEHASH);
        assertEq(vm.getNonce(ORIGINAL_DEPLOYER), PARAMETERS_TIMELOCK_NONCE + 1);
    }

    function test_deploy24h_refusesWrongNonce() public {
        DeployParametersTimelock24h script = new DeployParametersTimelock24h();
        vm.setNonce(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE - 1);
        vm.expectRevert("deployer nonce must be 153");
        script.run();
    }

    function test_renounce_refusedBefore24h() public {
        new ReplayUpgradeTimelock7d().run();
        RenounceDeployerExecutor7d script = new RenounceDeployerExecutor7d();
        vm.expectRevert("deploy the 24h timelock first");
        script.run();
    }

    /// @dev Full sequence in production order.
    function test_fullSequence_endState() public {
        new ReplayUpgradeTimelock7d().run();
        vm.setNonce(ORIGINAL_DEPLOYER, PARAMETERS_TIMELOCK_NONCE);
        new DeployParametersTimelock24h().run();
        new RenounceDeployerExecutor7d().run();

        _verifyParametersTimelock();
        _verifyUpgradeTimelockAsReplayed();
        TimelockController upgrade = TimelockController(payable(UPGRADE_TIMELOCK_7D));
        assertFalse(upgrade.hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER), "deployer executor on 7d");
        // The signer executor is granted on the 7d later, through its own 7-day schedule; the Safe executes until then.
        assertFalse(upgrade.hasRole(EXECUTOR_ROLE, SIGNER_EXECUTOR), "signer executor on 7d");
        assertTrue(TimelockController(payable(PARAMETERS_TIMELOCK_24H)).hasRole(EXECUTOR_ROLE, SIGNER_EXECUTOR));
    }
}
