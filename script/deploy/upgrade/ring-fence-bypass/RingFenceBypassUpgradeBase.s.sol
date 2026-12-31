// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {
    ITransparentUpgradeableProxy,
    ProxyAdmin
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ITimelockController} from "../../../../src/interfaces/ITimelockController.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {TimelockHelper} from "../../../utils/TimelockHelper.sol";

interface IRingFenceBypassUSD3 {
    function management() external view returns (address);
    function ringFenceBypass(address account) external view returns (bool);
    function setRingFenceBypass(address account, bool enabled) external;
}

interface IOwned {
    function owner() external view returns (address);
}

/// @notice Shared constants, checks and timelock operations for the USD3 ring-fence bypass upgrade: the USD3
/// implementation that adds `ringFenceBypass` (7d timelock) and the listing of the V1/V2 redemption auctions and the
/// buyback on it (24h timelock). The Main Safe proposes both.
abstract contract RingFenceBypassUpgradeBase is TimelockHelper {
    address internal constant USD3_PROXY = 0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc;
    address internal constant PROXY_ADMIN = 0x41C838664a9C64905537fF410333B9f5964cC596;
    address internal constant SAFE_ADDRESS = 0x33333333Bd7045F1A601A1E289D7AB21036fB5EF;
    address internal constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;

    /// @dev USD3RedemptionAuction (V1) proxy deployed by `script/deploy/usd3/RedeployUSD3RedemptionAuction.s.sol`.
    address internal constant AUCTION_PROXY = 0xc0a85920209F764e3C04d1db00B05313b9b8591e;
    /// @dev USD3RedemptionAuctionV2 proxy deployed by `script/deploy/usd3/DeployUSD3RedemptionAuctionV2.s.sol`.
    address internal constant AUCTION_V2_PROXY = 0xc25d55A04Fcc39Cc2Fd7b39c4015697b27e4ded9;
    /// @dev USD3Buyback proxy deployed by `script/deploy/usd3/DeployUSD3Buyback.s.sol`.
    address internal constant BUYBACK_PROXY = 0xC755C71266307463f39d20a543EC102AF50Af36a;

    /// @dev The implementation is deployed through the deterministic CREATE2 factory with this salt, so its address
    /// follows from the compiled bytecode and needs no input.
    bytes32 internal constant USD3_IMPL_SALT = keccak256("3Jane USD3 ring-fence bypass implementation");

    bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint256 internal constant SEVEN_DAY_DELAY = 7 days;
    uint256 internal constant ONE_DAY_DELAY = 1 days;

    /// @dev Address of the new USD3 implementation, derived from the bytecode compiled into this script.
    function _usd3Impl() internal pure returns (address) {
        return vm.computeCreate2Address(USD3_IMPL_SALT, keccak256(type(USD3).creationCode));
    }

    function _requireImplDeployed() internal view returns (address impl) {
        impl = _usd3Impl();
        require(impl.code.length > 0, "USD3 implementation not deployed: run 01_DeployUSD3Implementation");
    }

    function _upgraded() internal view returns (bool) {
        return address(uint160(uint256(vm.load(USD3_PROXY, IMPLEMENTATION_SLOT)))) == _usd3Impl();
    }

    function _requireUpgradeTopology() internal view {
        require(block.chainid == 1, "mainnet only");
        require(address(uint160(uint256(vm.load(USD3_PROXY, ADMIN_SLOT)))) == PROXY_ADMIN, "USD3 ProxyAdmin mismatch");
        require(ProxyAdmin(PROXY_ADMIN).owner() == UPGRADE_TIMELOCK_7D, "ProxyAdmin owner is not the 7d timelock");
        require(getMinDelay(UPGRADE_TIMELOCK_7D) == SEVEN_DAY_DELAY, "7d timelock delay mismatch");
        _requireSafeProposer(UPGRADE_TIMELOCK_7D);
    }

    function _requireListingTopology() internal view {
        require(block.chainid == 1, "mainnet only");
        require(IRingFenceBypassUSD3(USD3_PROXY).management() == TIMELOCK_24H, "USD3 management is not 24h timelock");
        require(getMinDelay(TIMELOCK_24H) == ONE_DAY_DELAY, "24h timelock delay mismatch");
        _requireSafeProposer(TIMELOCK_24H);
        require(
            AUCTION_PROXY.code.length > 0 && AUCTION_V2_PROXY.code.length > 0 && BUYBACK_PROXY.code.length > 0,
            "listed proxy has no code"
        );
        require(IOwned(AUCTION_PROXY).owner() == TIMELOCK_24H, "auction owner is not 24h timelock");
        require(IOwned(AUCTION_V2_PROXY).owner() == TIMELOCK_24H, "auction v2 owner is not 24h timelock");
        require(IOwned(BUYBACK_PROXY).owner() == TIMELOCK_24H, "buyback owner is not 24h timelock");
    }

    function _requireSafeProposer(address timelock_) private view {
        bytes32 proposerRole = ITimelockController(timelock_).PROPOSER_ROLE();
        (bool ok, bytes memory data) =
            timelock_.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", proposerRole, SAFE_ADDRESS));
        require(ok && data.length == 32 && abi.decode(data, (bool)), "Safe is not a timelock proposer");
    }

    function _upgradeOperation()
        internal
        pure
        returns (
            address[] memory targets,
            uint256[] memory values,
            bytes[] memory datas,
            bytes32 salt,
            bytes32 predecessor
        )
    {
        targets = new address[](1);
        values = new uint256[](1);
        datas = new bytes[](1);
        targets[0] = PROXY_ADMIN;
        datas[0] = abi.encodeCall(
            ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(USD3_PROXY), _usd3Impl(), bytes(""))
        );
        salt = generateSalt("USD3 ring-fence bypass upgrade");
    }

    function _listingOperation()
        internal
        pure
        returns (
            address[] memory targets,
            uint256[] memory values,
            bytes[] memory datas,
            bytes32 salt,
            bytes32 predecessor
        )
    {
        targets = new address[](3);
        values = new uint256[](3);
        datas = new bytes[](3);
        targets[0] = USD3_PROXY;
        targets[1] = USD3_PROXY;
        targets[2] = USD3_PROXY;
        datas[0] = abi.encodeCall(IRingFenceBypassUSD3.setRingFenceBypass, (AUCTION_PROXY, true));
        datas[1] = abi.encodeCall(IRingFenceBypassUSD3.setRingFenceBypass, (AUCTION_V2_PROXY, true));
        datas[2] = abi.encodeCall(IRingFenceBypassUSD3.setRingFenceBypass, (BUYBACK_PROXY, true));
        salt = generateSalt("USD3 ring-fence bypass listing");
    }

    function _upgradeOperationId() internal pure returns (bytes32) {
        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _upgradeOperation();
        return calculateBatchOperationId(targets, values, datas, predecessor, salt);
    }

    function _listingOperationId() internal pure returns (bytes32) {
        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _listingOperation();
        return calculateBatchOperationId(targets, values, datas, predecessor, salt);
    }
}
