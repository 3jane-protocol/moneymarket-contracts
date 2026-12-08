// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

import {Script, console2} from "forge-std/Script.sol";

import {BytecodeChecker} from "./BytecodeChecker.sol";

/// @title VerifyBytecode
/// @notice Verifies any deployed contract against this repository's source: deploys `ARTIFACT` locally with
/// `CONSTRUCTOR_ARGS` and compares runtime code with what is at `ADDRESS`. Reverts on a mismatch.
/// @dev Run it through `yarn verify:bytecode` (scripts/verify-bytecode.sh), which builds the source with an explicit
/// solc into a fresh artifact directory first. Read directly from the shared `out/`, an artifact can be stale or built
/// with another compiler: `forge script` only compiles the script's own imports, and a source with a floating pragma
/// is built with the newest installed solc unless one is pinned.
///
/// Env (set by the wrapper):
///   ADDRESS                deployed address to verify
///   ARTIFACT               `vm.getCode` identifier, e.g. `TimelockController.sol:TimelockController:0.8.22`
///   ARTIFACT_JSON          path of that artifact's JSON; its compiler settings are logged and checked
///   SOLC_VERSION           expected compiler version, e.g. `0.8.22`
///   CONSTRUCTOR_ARGS       ABI-encoded constructor arguments, hex (optional)
///   MODE                   `exact` (default), `ignore-metadata`, or `address-embeds`; see BytecodeChecker
///   FOUNDRY_CBOR_METADATA  `false` when the deployment was built without CBOR metadata
contract VerifyBytecode is Script, BytecodeChecker {
    function run() external {
        address target = vm.envAddress("ADDRESS");
        string memory artifact = vm.envString("ARTIFACT");
        bytes memory args = vm.envOr("CONSTRUCTOR_ARGS", bytes(""));
        MatchMode mode = _mode(vm.envOr("MODE", string("exact")));

        console2.log("chain id", block.chainid);
        console2.log("artifact", artifact);
        _checkArtifactSettings(vm.envString("ARTIFACT_JSON"), vm.envString("SOLC_VERSION"), artifact);

        address local = _deployFromArtifact(artifact, args);
        _requireCodeMatch(artifact, target, local, mode);
    }

    /// @dev Fails fast when the artifact was not built the way the caller asked, before any comparison is made.
    function _checkArtifactSettings(string memory path, string memory solc, string memory artifact) internal view {
        string memory json = vm.readFile(path);
        string memory version = vm.parseJsonString(json, ".metadata.compiler.version");
        console2.log("  solc     ", version);
        console2.log("  evm      ", vm.parseJsonString(json, ".metadata.settings.evmVersion"));
        console2.log("  runs     ", vm.parseJsonUint(json, ".metadata.settings.optimizer.runs"));
        bool viaIR =
            vm.keyExistsJson(json, ".metadata.settings.viaIR") && vm.parseJsonBool(json, ".metadata.settings.viaIR");
        console2.log("  via-IR   ", viaIR);
        require(
            _startsWith(version, string.concat(solc, "+")), "artifact built with a different solc than SOLC_VERSION"
        );

        bytes memory runtime = vm.getDeployedCode(artifact);
        bool hasCbor = _stripMetadata(runtime).length != runtime.length;
        bool wantCbor = keccak256(bytes(vm.envOr("FOUNDRY_CBOR_METADATA", string("true")))) != keccak256(bytes("false"));
        console2.log("  CBOR     ", hasCbor);
        require(hasCbor == wantCbor, "artifact CBOR metadata does not match FOUNDRY_CBOR_METADATA");
    }

    function _mode(string memory m) internal pure returns (MatchMode) {
        bytes32 h = keccak256(bytes(m));
        if (h == keccak256("exact")) return MatchMode.Exact;
        if (h == keccak256("ignore-metadata")) return MatchMode.IgnoreMetadata;
        if (h == keccak256("address-embeds")) return MatchMode.AllowAddressEmbeds;
        revert("MODE must be exact, ignore-metadata or address-embeds");
    }

    function _startsWith(string memory s, string memory prefix) internal pure returns (bool) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(prefix);
        if (b.length > a.length) return false;
        for (uint256 i; i < b.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }
}
