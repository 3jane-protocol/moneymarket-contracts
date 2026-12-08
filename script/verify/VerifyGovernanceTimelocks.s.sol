// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {stdJson} from "forge-std/StdJson.sol";

import {TimelockController} from "../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../deploy/governance/BaseGovernanceTimelocks.sol";
import {BytecodeChecker} from "../utils/BytecodeChecker.sol";

/// @title Governance timelock bytecode verification
/// @notice Verifies that the governance timelocks in `deployments/production.json` match this repo's source (solc
/// 0.8.22, default profile) on the chain the RPC points at (Ethereum or Base). The two timelocks were built with
/// different CBOR settings, so each has its own contract, run separately.
///
/// Usage:
///   forge script script/verify/VerifyGovernanceTimelocks.s.sol --tc VerifyParametersTimelock24h --rpc-url $RPC
///   FOUNDRY_CBOR_METADATA=false forge script script/verify/VerifyGovernanceTimelocks.s.sol \
///     --tc VerifyUpgradeTimelock7d --rpc-url $RPC
abstract contract VerifyGovernanceTimelock is BaseGovernanceTimelocks, BytecodeChecker {
    using stdJson for string;

    /// @dev Reads the timelock's address for the current chain and refuses a run under the wrong CBOR setting, which
    /// would otherwise report a mismatch on correct code.
    function _onchain(string memory key, bool cborMetadata) internal view returns (address) {
        bool cborOn = keccak256(bytes(vm.envOr("FOUNDRY_CBOR_METADATA", string("true")))) != keccak256("false");
        require(
            cborOn == cborMetadata, cborMetadata ? "unset FOUNDRY_CBOR_METADATA" : "set FOUNDRY_CBOR_METADATA=false"
        );
        string memory chain;
        if (block.chainid == 1) chain = "ethereum";
        else if (block.chainid == BASE_CHAIN_ID) chain = "base";
        else revert("Ethereum or Base only");
        return vm.readFile("deployments/production.json").readAddress(string.concat(".", chain, ".governance.", key));
    }
}

contract VerifyParametersTimelock24h is VerifyGovernanceTimelock {
    function run() external {
        address onchain = _onchain("ParametersTimelock24h", true);
        address local =
            address(new TimelockController(PARAMETERS_DELAY, _mainSafeOnly(), _parametersExecutors(), address(0)));
        _requireExactCodeMatch("ParametersTimelock24h", onchain, local);
    }
}

contract VerifyUpgradeTimelock7d is VerifyGovernanceTimelock {
    function run() external {
        address onchain = _onchain("UpgradeTimelock7d", false);
        address[] memory executors = new address[](2);
        executors[0] = MAIN_SAFE;
        executors[1] = ORIGINAL_DEPLOYER;
        address local = address(new TimelockController(UPGRADE_DELAY, _mainSafeOnly(), executors, address(0)));
        _requireExactCodeMatch("UpgradeTimelock7d", onchain, local);
    }
}
