// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script} from "forge-std/Script.sol";

import {TimelockController} from "../../../lib/openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Recreates the Ethereum governance timelocks on Base at their Ethereum addresses.
/// @dev Pinned to solc 0.8.22 and run under the default Foundry profile (via-IR, 999999 runs, Shanghai), not the
/// `script` profile (Cancun). The two Ethereum timelocks differ in one setting: the 24-hour build appends CBOR metadata
/// and the 7-day build does not, so the 7-day script runs with `FOUNDRY_CBOR_METADATA=false`. Each script checks its
/// compiled bytecode against Ethereum's before broadcasting.
abstract contract BaseGovernanceTimelocks is Script {
    uint256 internal constant BASE_CHAIN_ID = 8453;

    address internal constant MAIN_SAFE = 0x33333333Bd7045F1A601A1E289D7AB21036fB5EF;
    /// @dev Executor alongside the Safe on both Ethereum timelocks (replaced the deployer in blocks 26324045 /
    /// 26511251).
    address internal constant SIGNER_EXECUTOR = 0x1B542b6Ab19f169204a7226b3a452C98038bd384;
    /// @dev Created both Ethereum timelocks and the Safe. CREATE address of the 24-hour timelock is fixed by its nonce.
    address internal constant ORIGINAL_DEPLOYER = 0x1226858E04b9d077258F153275613734421cD06B;

    address internal constant PARAMETERS_TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    uint64 internal constant PARAMETERS_TIMELOCK_NONCE = 153;
    uint256 internal constant PARAMETERS_DELAY = 1 days;
    bytes32 internal constant PARAMETERS_RUNTIME_CODEHASH =
        0x79f11551a4392781c2902a0ff766a6ebea861b7445c3f8280a40f6ae5f460fe3;

    address internal constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    uint256 internal constant UPGRADE_DELAY = 7 days;
    bytes32 internal constant UPGRADE_RUNTIME_CODEHASH =
        0xf7ae5c490a52555d372e0bc87da43abe3e15a36c2be22c2c45bdcd3e29f252b6;

    /// @dev Deterministic CREATE2 deployer (Arachnid): calldata is `salt ‖ initcode`.
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 internal constant UPGRADE_SALT = bytes32("3jane-7d");
    /// @dev Initcode of Ethereum tx 0xb4161b644e0aeacbffd16ebadc6504df8da933d0a7c1fb1da7fe0a3583c54354.
    bytes32 internal constant UPGRADE_INITCODE_HASH =
        0xb3cb714456027584e2aa2e9381e444cb9ec2db6ed104f864d22c6e17ff4e5213;

    bytes32 internal constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    bytes32 internal constant CANCELLER_ROLE = keccak256("CANCELLER_ROLE");

    /// @dev The 7-day timelock's constructor arguments as deployed on Ethereum: executors are the Safe and the
    /// deployer.
    function _upgradeInitcode() internal pure returns (bytes memory initcode) {
        address[] memory executors = new address[](2);
        executors[0] = MAIN_SAFE;
        executors[1] = ORIGINAL_DEPLOYER;
        initcode = abi.encodePacked(
            type(TimelockController).creationCode, abi.encode(UPGRADE_DELAY, _mainSafeOnly(), executors, address(0))
        );
    }

    /// @dev The 24-hour timelock is recreated directly in its current Ethereum role state.
    function _parametersExecutors() internal pure returns (address[] memory executors) {
        executors = new address[](2);
        executors[0] = MAIN_SAFE;
        executors[1] = SIGNER_EXECUTOR;
    }

    function _mainSafeOnly() internal pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = MAIN_SAFE;
    }

    function _requireBase() internal view {
        require(block.chainid == BASE_CHAIN_ID, "Base only");
    }

    /// @dev Roles common to both timelocks on Ethereum: Safe proposes, cancels, executes; nobody but the timelock
    /// itself administers roles; the original deployer holds nothing.
    function _verifyCommon(address timelock, uint256 delay) internal view {
        TimelockController t = TimelockController(payable(timelock));
        require(t.getMinDelay() == delay, "delay mismatch");
        require(t.hasRole(PROPOSER_ROLE, MAIN_SAFE), "Safe not proposer");
        require(t.hasRole(CANCELLER_ROLE, MAIN_SAFE), "Safe not canceller");
        require(t.hasRole(EXECUTOR_ROLE, MAIN_SAFE), "Safe not executor");
        require(t.hasRole(DEFAULT_ADMIN_ROLE, timelock), "timelock not self-admin");
        require(!t.hasRole(DEFAULT_ADMIN_ROLE, MAIN_SAFE), "Safe is admin");
        require(!t.hasRole(DEFAULT_ADMIN_ROLE, ORIGINAL_DEPLOYER), "deployer is admin");
        require(!t.hasRole(PROPOSER_ROLE, ORIGINAL_DEPLOYER), "deployer is proposer");
        require(!t.hasRole(CANCELLER_ROLE, ORIGINAL_DEPLOYER), "deployer is canceller");
        require(!t.hasRole(EXECUTOR_ROLE, address(0)), "open executor");
    }

    function _verifyParametersTimelock() internal view {
        require(PARAMETERS_TIMELOCK_24H.codehash == PARAMETERS_RUNTIME_CODEHASH, "24h runtime differs from Ethereum");
        _verifyCommon(PARAMETERS_TIMELOCK_24H, PARAMETERS_DELAY);
        TimelockController t = TimelockController(payable(PARAMETERS_TIMELOCK_24H));
        require(t.hasRole(EXECUTOR_ROLE, SIGNER_EXECUTOR), "signer not executor");
        require(!t.hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER), "deployer is executor");
    }

    /// @dev Executor is the Safe only until the Safe grants SIGNER_EXECUTOR through this timelock's own 7-day delay.
    function _verifyUpgradeTimelock() internal view {
        require(UPGRADE_TIMELOCK_7D.codehash == UPGRADE_RUNTIME_CODEHASH, "7d runtime differs from Ethereum");
        _verifyCommon(UPGRADE_TIMELOCK_7D, UPGRADE_DELAY);
        require(
            !TimelockController(payable(UPGRADE_TIMELOCK_7D)).hasRole(EXECUTOR_ROLE, ORIGINAL_DEPLOYER),
            "deployer is executor"
        );
    }
}
