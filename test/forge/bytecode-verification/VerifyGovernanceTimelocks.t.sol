// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";
import {BytecodeChecker} from "../../../script/utils/BytecodeChecker.sol";

/// @title Governance timelock bytecode verification
/// @notice Verifies that the 24-hour and 7-day timelocks on Ethereum and Base match this repo's source (solc 0.8.22,
/// default profile). The two were built with different CBOR settings, hence one contract each.
///
/// Usage (needs ETH_RPC_URL and BASE_RPC_URL):
///   FOUNDRY_TEST=test/forge/bytecode-verification forge test --match-contract VerifyParametersTimelock24hBytecode -vv
///   FOUNDRY_CBOR_METADATA=false FOUNDRY_TEST=test/forge/bytecode-verification \
///     forge test --match-contract VerifyUpgradeTimelock7dBytecode -vv
/// or both: `yarn test:forge:fork:bytecode`
abstract contract GovernanceTimelockBytecode is Test, BytecodeChecker, BaseGovernanceTimelocks {
    using stdJson for string;

    function _registry(string memory chain, string memory key) internal view returns (address) {
        string memory json = vm.readFile("deployments/production.json");
        return json.readAddress(string.concat(".", chain, ".governance.", key));
    }
}

contract VerifyParametersTimelock24hBytecode is GovernanceTimelockBytecode {
    function test_verifyBytecode_ethereum() public {
        if (_forkOrSkip("ETH_RPC_URL", true)) _verify("ethereum");
    }

    function test_verifyBytecode_base() public {
        if (_forkOrSkip("BASE_RPC_URL", true)) _verify("base");
    }

    function _verify(string memory chain) internal {
        address onchain = _registry(chain, "ParametersTimelock24h");
        address local =
            address(new TimelockController(PARAMETERS_DELAY, _mainSafeOnly(), _parametersExecutors(), address(0)));
        _requireExactCodeMatch(string.concat(chain, " ParametersTimelock24h"), onchain, local);
    }
}

contract VerifyUpgradeTimelock7dBytecode is GovernanceTimelockBytecode {
    function test_verifyBytecode_ethereum() public {
        if (_forkOrSkip("ETH_RPC_URL", false)) _verify("ethereum");
    }

    function test_verifyBytecode_base() public {
        if (_forkOrSkip("BASE_RPC_URL", false)) _verify("base");
    }

    function _verify(string memory chain) internal {
        address onchain = _registry(chain, "UpgradeTimelock7d");
        address[] memory executors = new address[](2);
        executors[0] = MAIN_SAFE;
        executors[1] = ORIGINAL_DEPLOYER;
        address local = address(new TimelockController(UPGRADE_DELAY, _mainSafeOnly(), executors, address(0)));
        _requireExactCodeMatch(string.concat(chain, " UpgradeTimelock7d"), onchain, local);
    }
}
