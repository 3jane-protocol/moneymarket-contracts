// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";
import {BytecodeChecker} from "../../../script/utils/BytecodeChecker.sol";

/// @notice Shared setup: forks the chain named in `deployments/production.json` and reads governance addresses from it.
/// @dev Matching needs the deployment's compiler settings: the default profile, plus the CBOR setting each subclass
/// names. Under other settings, or without the chain's RPC env var, tests skip. Run with
/// `yarn test:forge:fork:governance-bytecode`.
abstract contract GovernanceBytecodeForkBase is Test, BytecodeChecker, BaseGovernanceTimelocks {
    using stdJson for string;

    string internal registry;

    /// @dev Whether this suite's timelock was built with CBOR metadata.
    function _cborMetadata() internal pure virtual returns (bool);

    function setUp() public {
        registry = vm.readFile("deployments/production.json");
    }

    /// @dev Forks `chain` ("ethereum" or "base") at its latest block; false (and the test skips) when not runnable.
    function _fork(string memory chain) internal returns (bool) {
        string memory profile = vm.envOr("FOUNDRY_PROFILE", string("default"));
        bool cborOff = keccak256(bytes(vm.envOr("FOUNDRY_CBOR_METADATA", string("")))) == keccak256("false");
        if (keccak256(bytes(profile)) != keccak256("default") || cborOff == _cborMetadata()) {
            vm.skip(true);
            return false;
        }
        string memory rpcUrl;
        if (keccak256(bytes(chain)) == keccak256("base")) {
            rpcUrl = vm.envOr("BASE_RPC_URL", string(""));
        } else {
            rpcUrl = vm.envOr("MAINNET_RPC_URL", string(""));
            if (bytes(rpcUrl).length == 0) rpcUrl = vm.envOr("ETH_RPC_URL", string(""));
        }
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return false;
        }
        vm.createSelectFork(rpcUrl);
        assertEq(block.chainid, registry.readUint(string.concat(".", chain, ".chainId")), "RPC is on the wrong chain");
        return true;
    }

    function _governance(string memory chain, string memory key) internal view returns (address) {
        return registry.readAddress(string.concat(".", chain, ".governance.", key));
    }
}

/// @notice 24-hour parameters timelock on Ethereum and Base. Default profile, CBOR metadata on, as deployed.
contract GovernanceBytecode24hForkTest is GovernanceBytecodeForkBase {
    function _cborMetadata() internal pure override returns (bool) {
        return true;
    }

    function test_ethereum_parametersTimelock24h_matchesSource() public {
        _check("ethereum");
    }

    function test_base_parametersTimelock24h_matchesSource() public {
        _check("base");
    }

    function _check(string memory chain) internal {
        if (!_fork(chain)) return;
        address onchain = _governance(chain, "ParametersTimelock24h");
        assertEq(onchain, PARAMETERS_TIMELOCK_24H, "registry address");
        // Runtime code has no constructor-dependent immutables; the current role state is used for the reference.
        address local =
            address(new TimelockController(PARAMETERS_DELAY, _mainSafeOnly(), _parametersExecutors(), address(0)));
        _requireExactCodeMatch(string.concat(chain, " ParametersTimelock24h"), onchain, local);
        assertEq(onchain.codehash, PARAMETERS_RUNTIME_CODEHASH, "pinned runtime code hash");
    }
}

/// @notice 7-day upgrade timelock on Ethereum and Base. Default profile with `FOUNDRY_CBOR_METADATA=false`, as
/// deployed.
contract GovernanceBytecode7dForkTest is GovernanceBytecodeForkBase {
    function _cborMetadata() internal pure override returns (bool) {
        return false;
    }

    function test_ethereum_upgradeTimelock7d_matchesSource() public {
        _check("ethereum");
    }

    function test_base_upgradeTimelock7d_matchesSource() public {
        _check("base");
    }

    function _check(string memory chain) internal {
        if (!_fork(chain)) return;
        address onchain = _governance(chain, "UpgradeTimelock7d");
        assertEq(onchain, UPGRADE_TIMELOCK_7D, "registry address");
        address local;
        bytes memory initcode = _upgradeInitcode();
        assembly ("memory-safe") {
            local := create(0, add(initcode, 0x20), mload(initcode))
        }
        _requireExactCodeMatch(string.concat(chain, " UpgradeTimelock7d"), onchain, local);
        assertEq(onchain.codehash, UPGRADE_RUNTIME_CODEHASH, "pinned runtime code hash");
    }
}
