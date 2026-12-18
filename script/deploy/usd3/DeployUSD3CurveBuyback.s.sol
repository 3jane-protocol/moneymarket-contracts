// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {
    TransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {USD3CurveBuyback} from "../../../src/usd3/USD3CurveBuyback.sol";

/// @title DeployUSD3CurveBuyback
/// @notice Deploys the USD3CurveBuyback implementation behind a TransparentUpgradeableProxy. The proxy's ProxyAdmin is
/// owned by the 7d upgrade timelock; the contract owner is the 24h parameters timelock.
/// @dev EXECUTOR=<hot wallet> forge script script/deploy/usd3/DeployUSD3CurveBuyback.s.sol --rpc-url $ETH_RPC_URL \
///        --broadcast --verify
contract DeployUSD3CurveBuyback is Script {
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address internal constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;

    function run() external returns (address proxy) {
        require(block.chainid == 1, "mainnet only");
        address executor = vm.envAddress("EXECUTOR");
        require(executor != address(0), "invalid EXECUTOR");

        vm.startBroadcast();
        USD3CurveBuyback impl = new USD3CurveBuyback();
        proxy = address(
            new TransparentUpgradeableProxy(
                address(impl),
                UPGRADE_TIMELOCK_7D,
                abi.encodeCall(USD3CurveBuyback.initialize, (TIMELOCK_24H, executor))
            )
        );
        vm.stopBroadcast();

        _verify(proxy, address(impl), executor);
        console2.log("USD3CurveBuyback proxy:", proxy);
        console2.log("Implementation:", address(impl));
        console2.log("ProxyAdmin:", _proxyAdmin(proxy));
    }

    function verify(address proxy) external view {
        address impl = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        _verify(proxy, impl, vm.envAddress("EXECUTOR"));
        console2.log("Implementation:", impl);
    }

    function _verify(address proxy, address impl, address executor) private view {
        require(proxy.code.length > 0 && impl.code.length > 0, "no code");
        require(
            address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT)))) == impl,
            "implementation mismatch"
        );
        require(ProxyAdmin(_proxyAdmin(proxy)).owner() == UPGRADE_TIMELOCK_7D, "proxy admin owner mismatch");
        require(USD3CurveBuyback(proxy).owner() == TIMELOCK_24H, "owner mismatch");
        require(USD3CurveBuyback(proxy).executor() == executor, "executor mismatch");
    }

    function _proxyAdmin(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT))));
    }
}
