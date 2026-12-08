// SPDX-License-Identifier: GPL-2.0-or-later
// Pinned to 0.8.22 because it imports the timelock scripts, which are. A file and its imports compile under one solc,
// so a deployment built with another version (e.g. LCC on 0.8.35) needs a sibling file with that pragma.
pragma solidity 0.8.22;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";
import {BaseGovernanceTimelocks} from "../../../script/deploy/governance/BaseGovernanceTimelocks.sol";

/// Every bytecode check for deployed contracts lives in this file. To cover a new deployment, add a test to the suite
/// matching its build settings (`DeployedBytecodeForkTest` for CBOR metadata on, `DeployedBytecodeNoCborForkTest` for
/// `FOUNDRY_CBOR_METADATA=false`): fork its chain, deploy the source locally with `new` and the deployment's
/// constructor arguments, and call `_requireCodeMatch`. Read addresses from `deployments/production.json`.
/// Run with `yarn test:forge:fork:bytecode`.

/// @title BytecodeChecker
/// @notice Proves that deployed runtime code was built from this repository's source: deploy a local reference from
/// current source with the deployment's constructor arguments, then compare runtime code. Every check reverts on a
/// mismatch, so a test's result can be trusted, and logs the mismatching byte ranges first.
/// @dev Adapted from cash-v3 `scripts/utils/ContractCodeChecker.sol`. A match only holds under the compiler settings
/// the deployment used (profile, `FOUNDRY_CBOR_METADATA`, EVM version), so callers must run under those settings.
///
/// Modes:
///  - `Exact`: byte-for-byte equality, metadata included. Right for contracts that embed no addresses of their own:
///    constructor-argument immutables bake identically into a local deploy made with the same arguments.
///  - `IgnoreMetadata`: equality after stripping the trailing CBOR metadata of both sides. For diagnosing a build whose
///    metadata differs (source paths, compiler build) but whose code is meant to be the same; weaker than `Exact`.
///  - `AllowAddressEmbeds`: equality except for 20-byte windows that form a consistent `local => on-chain` address
///    binding, where the local address holds code. Needed for UUPS implementations (they embed their own address) and
///    contracts calling linked libraries; each library binding is checked recursively under the same rule. A contract
///    with no embeds finds no bindings and reduces to `Exact`.
abstract contract BytecodeChecker {
    enum MatchMode {
        Exact,
        IgnoreMetadata,
        AllowAddressEmbeds
    }

    uint256 private constant _MAX_LOGGED_SEGMENTS = 8;

    /// @dev `local => on-chain` bindings found while reconciling address embeds; reset per top-level check.
    address[] private _bindingLocal;
    address[] private _bindingOnchain;

    /// @notice Reverts unless `onchain` and `local` have matching runtime code under `mode`.
    function _requireCodeMatch(string memory label, address onchain, address local, MatchMode mode) internal {
        bytes memory oc = onchain.code;
        bytes memory lc = local.code;
        require(oc.length != 0, string.concat(label, ": no code on-chain"));
        require(lc.length != 0, string.concat(label, ": local reference has no code"));
        console2.log(string.concat("== ", label));
        console2.log("  on-chain %s  %s bytes", onchain, oc.length);
        console2.logBytes32(keccak256(oc));
        console2.log("  local    %s  %s bytes", local, lc.length);
        console2.logBytes32(keccak256(lc));

        if (mode == MatchMode.Exact) {
            _requireEqual(label, oc, lc);
            console2.log(string.concat("  [OK] ", label, ": exact match"));
        } else if (mode == MatchMode.IgnoreMetadata) {
            _requireEqual(label, _stripMetadata(oc), _stripMetadata(lc));
            console2.log(string.concat("  [OK] ", label, ": match ignoring metadata"));
        } else {
            delete _bindingLocal;
            delete _bindingOnchain;
            _requireEmbedMatch(label, onchain, local);
            console2.log(string.concat("  [OK] ", label, ": match with address embeds reconciled"));
        }
    }

    /// @notice Shorthand for the common case: exact match.
    function _requireExactCodeMatch(string memory label, address onchain, address local) internal {
        _requireCodeMatch(label, onchain, local, MatchMode.Exact);
    }

    /// @notice Runtime code without its trailing CBOR metadata. Solidity appends `cbor ‖ uint16 length`; the code is
    /// returned unchanged when the tail does not decode as a CBOR map (e.g. built with `cbor_metadata = false`).
    function _stripMetadata(bytes memory code) internal pure returns (bytes memory) {
        uint256 n = code.length;
        if (n < 2) return code;
        uint256 len = (uint256(uint8(code[n - 2])) << 8) | uint8(code[n - 1]);
        if (len == 0 || len + 2 > n) return code;
        uint8 head = uint8(code[n - 2 - len]);
        if (head < 0xa1 || head > 0xa5) return code;
        bytes memory out = new bytes(n - 2 - len);
        for (uint256 i; i < out.length; ++i) {
            out[i] = code[i];
        }
        return out;
    }

    // ------------------------------------------------------------------------------------------------------------------
    // Exact comparison with diagnostics
    // ------------------------------------------------------------------------------------------------------------------

    function _requireEqual(string memory label, bytes memory oc, bytes memory lc) private pure {
        if (keccak256(oc) == keccak256(lc)) return;
        if (oc.length != lc.length) {
            console2.log("  length differs: on-chain %s, local %s", oc.length, lc.length);
        }
        _logMismatches(oc, lc);
        revert(string.concat(label, ": bytecode mismatch"));
    }

    function _logMismatches(bytes memory oc, bytes memory lc) private pure {
        uint256 n = oc.length < lc.length ? oc.length : lc.length;
        uint256 logged;
        uint256 i;
        while (i < n && logged < _MAX_LOGGED_SEGMENTS) {
            if (oc[i] == lc[i]) {
                ++i;
                continue;
            }
            uint256 start = i;
            while (i < n && oc[i] != lc[i]) {
                ++i;
            }
            console2.log("  mismatch at bytes [%s, %s)", start, i);
            console2.logBytes(_slice(oc, start, i));
            console2.logBytes(_slice(lc, start, i));
            ++logged;
        }
        if (logged == _MAX_LOGGED_SEGMENTS) console2.log("  (further mismatches not shown)");
    }

    function _slice(bytes memory b, uint256 start, uint256 end) private pure returns (bytes memory out) {
        if (end - start > 64) end = start + 64;
        out = new bytes(end - start);
        for (uint256 k; k < out.length; ++k) {
            out[k] = b[start + k];
        }
    }

    // ------------------------------------------------------------------------------------------------------------------
    // Address-embed reconciliation
    // ------------------------------------------------------------------------------------------------------------------

    /// @dev Bindings are shared across the library tree so they stay consistent, but each level only recurses into
    /// the ones it discovered; otherwise a library re-verifies its parent (whose self-binding it sees) forever.
    function _requireEmbedMatch(string memory label, address onchain, address local) private {
        bytes memory oc = onchain.code;
        bytes memory lc = local.code;
        require(oc.length != 0, string.concat(label, ": no code on-chain"));
        require(lc.length != 0, string.concat(label, ": local reference has no code"));
        if (oc.length != lc.length) {
            console2.log("  length differs: on-chain %s, local %s", oc.length, lc.length);
            revert(string.concat(label, ": bytecode length mismatch"));
        }

        uint256 first = _bindingLocal.length;
        uint256 i;
        while (i < lc.length) {
            if (lc[i] == oc[i]) {
                ++i;
                continue;
            }
            i = _consumeBindingWindow(label, lc, oc, i);
        }

        // Snapshot first: the recursive call appends to the shared arrays.
        address[] memory locals = _bindingLocal;
        address[] memory onchains = _bindingOnchain;
        for (uint256 j = first; j < locals.length; ++j) {
            if (locals[j] == local) {
                require(onchains[j] == onchain, string.concat(label, ": self-address binding mismatch"));
            } else {
                _requireEmbedMatch(string.concat(label, ".lib"), onchains[j], locals[j]);
            }
        }
    }

    /// @dev Reads the mismatch at `i` as part of an embedded address: tries each window start from `i` back to `i - 19`
    /// (every earlier byte matched) and takes the first whose local 20 bytes are a code-bearing address with a
    /// consistent binding. Requiring code pins the alignment: a window slid off a real PUSH20 operand yields an address
    /// with no code. Returns the index after the window.
    function _consumeBindingWindow(string memory label, bytes memory lc, bytes memory oc, uint256 i)
        private
        returns (uint256)
    {
        uint256 sMin = i >= 19 ? i - 19 : 0;
        for (uint256 s = i + 1; s > sMin;) {
            --s;
            if (s + 20 > lc.length) continue;
            address la = _addrAt(lc, s);
            if (la == address(0) || la.code.length == 0) continue;
            address oa = _addrAt(oc, s);
            (bool known, address expected) = _binding(la);
            if (known && expected != oa) continue;
            if (!known) {
                _bindingLocal.push(la);
                _bindingOnchain.push(oa);
            }
            return s + 20;
        }
        _logMismatches(oc, lc);
        revert(string.concat(label, ": unexplained bytecode mismatch"));
    }

    function _binding(address localAddr) private view returns (bool, address) {
        for (uint256 j; j < _bindingLocal.length; ++j) {
            if (_bindingLocal[j] == localAddr) return (true, _bindingOnchain[j]);
        }
        return (false, address(0));
    }

    function _addrAt(bytes memory code, uint256 offset) private pure returns (address) {
        uint256 value;
        for (uint256 k; k < 20; ++k) {
            value = (value << 8) | uint8(code[offset + k]);
        }
        return address(uint160(value));
    }
}

/// @notice Forks a chain named in `deployments/production.json` and reads addresses from it.
/// @dev A match needs the deployment's compiler settings: the default profile and the CBOR setting the suite names.
/// Under other settings, or without the chain's RPC env var, tests skip rather than report a false mismatch.
abstract contract DeployedBytecodeForkBase is Test, BytecodeChecker, BaseGovernanceTimelocks {
    using stdJson for string;

    string internal registry;

    /// @dev Whether this suite's deployments were built with CBOR metadata.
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

    /// @dev Address at `.<chain>.<key>` in the registry, e.g. key "governance.ParametersTimelock24h".
    function _deployed(string memory chain, string memory key) internal view returns (address) {
        return registry.readAddress(string.concat(".", chain, ".", key));
    }
}

/// @notice Deployments built under the default profile with CBOR metadata on.
contract DeployedBytecodeForkTest is DeployedBytecodeForkBase {
    function _cborMetadata() internal pure override returns (bool) {
        return true;
    }

    // ---- 24-hour parameters timelock (solc 0.8.22, Ethereum and Base) ----

    function test_ethereum_parametersTimelock24h() public {
        _checkParametersTimelock24h("ethereum");
    }

    function test_base_parametersTimelock24h() public {
        _checkParametersTimelock24h("base");
    }

    function _checkParametersTimelock24h(string memory chain) internal {
        if (!_fork(chain)) return;
        address onchain = _deployed(chain, "governance.ParametersTimelock24h");
        assertEq(onchain, PARAMETERS_TIMELOCK_24H, "registry address");
        // Runtime code has no constructor-dependent immutables; the current role state is used for the reference.
        address local =
            address(new TimelockController(PARAMETERS_DELAY, _mainSafeOnly(), _parametersExecutors(), address(0)));
        _requireExactCodeMatch(string.concat(chain, " ParametersTimelock24h"), onchain, local);
        assertEq(onchain.codehash, PARAMETERS_RUNTIME_CODEHASH, "pinned runtime code hash");
    }
}

/// @notice Deployments built under the default profile with `FOUNDRY_CBOR_METADATA=false`.
contract DeployedBytecodeNoCborForkTest is DeployedBytecodeForkBase {
    function _cborMetadata() internal pure override returns (bool) {
        return false;
    }

    // ---- 7-day upgrade timelock (solc 0.8.22, Ethereum and Base) ----

    function test_ethereum_upgradeTimelock7d() public {
        _checkUpgradeTimelock7d("ethereum");
    }

    function test_base_upgradeTimelock7d() public {
        _checkUpgradeTimelock7d("base");
    }

    function _checkUpgradeTimelock7d(string memory chain) internal {
        if (!_fork(chain)) return;
        address onchain = _deployed(chain, "governance.UpgradeTimelock7d");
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
