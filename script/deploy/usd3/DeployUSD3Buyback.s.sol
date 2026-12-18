// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {
    TransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {USD3Buyback} from "../../../src/usd3/USD3Buyback.sol";

/// @title DeployUSD3Buyback
/// @notice Deploys the USD3Buyback implementation behind a TransparentUpgradeableProxy. The proxy's ProxyAdmin is owned
/// by the 7d upgrade timelock; the contract owner is the 24h parameters timelock. The initial call targets are the Frax
/// frxUSD/USDC custodian (1:1 USDC -> frxUSD mint) and the Curve frxUSD/USD3 pool.
/// @dev EXECUTOR=<hot wallet> forge script script/deploy/usd3/DeployUSD3Buyback.s.sol --rpc-url $ETH_RPC_URL \
///        --broadcast --verify
contract DeployUSD3Buyback is Script {
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address internal constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    address internal constant FRAX_USDC_CUSTODIAN = 0x4F95C5bA0C7c69FB2f9340E190cCeE890B3bd87c;
    address internal constant CURVE_FRXUSD_USD3 = 0x7BA89Bc658c07569cfa6d7947adAA80181a24568;

    function run() external returns (address proxy) {
        require(block.chainid == 1, "mainnet only");
        address executor = vm.envAddress("EXECUTOR");
        require(executor != address(0), "invalid EXECUTOR");

        vm.startBroadcast();
        USD3Buyback impl = new USD3Buyback();
        proxy = address(
            new TransparentUpgradeableProxy(
                address(impl),
                UPGRADE_TIMELOCK_7D,
                abi.encodeCall(USD3Buyback.initialize, (TIMELOCK_24H, executor, _targets()))
            )
        );
        vm.stopBroadcast();

        _verify(proxy, address(impl), executor);
        console2.log("USD3Buyback proxy:", proxy);
        console2.log("Implementation:", address(impl));
        console2.log("ProxyAdmin:", _proxyAdmin(proxy));
    }

    function verify(address proxy) external view {
        address impl = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        _verify(proxy, impl, vm.envAddress("EXECUTOR"));
        console2.log("Implementation:", impl);
    }

    function _targets() private pure returns (address[] memory targets) {
        targets = new address[](2);
        targets[0] = FRAX_USDC_CUSTODIAN;
        targets[1] = CURVE_FRXUSD_USD3;
    }

    function _verify(address proxy, address impl, address executor) private view {
        require(proxy.code.length > 0 && impl.code.length > 0, "no code");
        require(
            address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT)))) == impl,
            "implementation mismatch"
        );
        require(ProxyAdmin(_proxyAdmin(proxy)).owner() == UPGRADE_TIMELOCK_7D, "proxy admin owner mismatch");
        USD3Buyback buyback = USD3Buyback(proxy);
        require(buyback.owner() == TIMELOCK_24H, "owner mismatch");
        require(buyback.executor() == executor, "executor mismatch");
        require(buyback.allowedTarget(FRAX_USDC_CUSTODIAN), "custodian not allowed");
        require(buyback.allowedTarget(CURVE_FRXUSD_USD3), "pool not allowed");
    }

    function _proxyAdmin(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT))));
    }
}
