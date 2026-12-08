// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Test} from "forge-std/Test.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";
import {DeployUpgradeTimelock7d} from "../../../script/deploy/governance/DeployUpgradeTimelock7d.s.sol";

/// @notice Rehearses the 7-day timelock on a Base fork. Needs `FOUNDRY_CBOR_METADATA=false`, as on Ethereum.
/// @dev Skipped unless BASE_RPC_URL is set. Run with `yarn test:forge:fork:base-governance`. The 24-hour timelock has
/// its own test (different compile setting); here only its existence matters, so it is stubbed with `vm.etch`.
contract BaseUpgradeTimelock7dForkTest is Test, BaseGovernanceTimelocks {
    uint256 internal constant FORK_BLOCK = 67_787_907;

    function setUp() public {
        string memory rpcUrl = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpcUrl, FORK_BLOCK);
        assertEq(UPGRADE_TIMELOCK_7D.code.length, 0, "7d already on Base at fork block");
    }

    function test_deploy7d_landsAtEthereumAddress_andDeployerRenounces() public {
        vm.etch(PARAMETERS_TIMELOCK_24H, hex"00");
        uint64 nonceBefore = vm.getNonce(ORIGINAL_DEPLOYER);

        address timelock = new DeployUpgradeTimelock7d().run();

        assertEq(timelock, UPGRADE_TIMELOCK_7D);
        assertEq(timelock.codehash, UPGRADE_RUNTIME_CODEHASH);
        TimelockController t = TimelockController(payable(timelock));
        assertFalse(t.hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER), "deployer still executor");
        assertTrue(t.hasRole(EXECUTOR_ROLE, MAIN_SAFE));
        assertEq(vm.getNonce(ORIGINAL_DEPLOYER), nonceBefore + 2, "two deployer transactions");
    }

    function test_deploy7d_refusedBefore24h() public {
        DeployUpgradeTimelock7d script = new DeployUpgradeTimelock7d();
        vm.expectRevert("deploy the 24h timelock first");
        script.run();
    }
}
