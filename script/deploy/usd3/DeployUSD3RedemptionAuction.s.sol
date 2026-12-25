// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {
    TransparentUpgradeableProxy
} from "../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

import {USD3RedemptionAuction} from "../../../src/usd3/USD3RedemptionAuction.sol";
import {USD3MorphoUnwinder} from "../../../src/usd3/USD3MorphoUnwinder.sol";
import {IMorphoBlueMarket} from "../../../src/usd3/interfaces/IMorphoBlueMarket.sol";

/// @title DeployUSD3RedemptionAuction
/// @notice Deploys the USD3RedemptionAuction implementation behind a TransparentUpgradeableProxy, deploys the
/// USD3MorphoUnwinder for the Morpho Blue USD3/USDC market and wires both. The proxy's ProxyAdmin is owned by the 7d
/// upgrade timelock. The broadcaster owns the auction only inside this broadcast: it allowlists the unwinder, sets the
/// idle and spread recipients and the operator, then transfers ownership to the 24h parameters timelock. The SEAL Safe
/// posts the roots and receives idle USDC and the spread; the borrower is the origination account.
/// @dev forge script script/deploy/usd3/DeployUSD3RedemptionAuction.s.sol --rpc-url $ETH_RPC_URL --broadcast --verify
contract DeployUSD3RedemptionAuction is Script {
    address internal constant USD3 = 0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address internal constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    /// @dev Origination account whose MorphoCredit debt each claim repays.
    address internal constant ORIGINATION = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;
    /// @dev SEAL Safe: posts each round's Merkle root and receives idle USDC and the swept spread.
    address internal constant SEAL_SAFE = 0x481c00388C0569Fd77db5574fdb71945dA5ee59a;
    /// @dev Moves idle USDC to the idle recipient and nothing else.
    address internal constant OPERATOR = 0x3fd1e0EAbe3dD5BCde78CeF45FF34D0A69b5642A;

    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant USD3_USDC_ORACLE = 0x68b4c2B2b2e245AB54a3bD55DfD5A9d84f029C06;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint256 internal constant USD3_USDC_LLTV = 0.915e18;
    bytes32 internal constant USD3_USDC_MARKET = 0xe3df58f9d3011b7481ff36b939fa5f8da642f34ea5792d25d3958dbf1efa26d7;
    /// @dev Matches SEAL's 8% bid cap, below the 8.5% (1 - LLTV) the unwinder accepts.
    uint16 internal constant MAX_DISCOUNT_BPS = 800;

    function run() external returns (address proxy, address unwinder) {
        require(block.chainid == 1, "mainnet only");
        require(USD3.code.length > 0 && MORPHO_BLUE.code.length > 0 && SEAL_SAFE.code.length > 0, "missing code");
        require(_marketParams().collateralToken == USD3 && _id(_marketParams()) == USD3_USDC_MARKET, "market mismatch");
        (,,,, uint128 lastUpdate,) = IMorphoBlueMarket(MORPHO_BLUE).market(USD3_USDC_MARKET);
        require(lastUpdate != 0, "market not created");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        USD3RedemptionAuction impl = new USD3RedemptionAuction(USD3, USDC);
        proxy = address(
            new TransparentUpgradeableProxy(
                address(impl),
                UPGRADE_TIMELOCK_7D,
                abi.encodeCall(USD3RedemptionAuction.initialize, (deployer, ORIGINATION, SEAL_SAFE))
            )
        );
        unwinder = address(new USD3MorphoUnwinder(proxy, MORPHO_BLUE, _marketParams(), MAX_DISCOUNT_BPS));

        USD3RedemptionAuction auction = USD3RedemptionAuction(proxy);
        auction.setSource(unwinder, true);
        auction.setIdleRecipient(_idleRecipient());
        auction.setSpreadRecipient(SEAL_SAFE);
        auction.setOperator(_operator());
        auction.transferOwnership(TIMELOCK_24H);
        vm.stopBroadcast();

        _verify(proxy, address(impl), unwinder);
        console2.log("USD3RedemptionAuction proxy:", proxy);
        console2.log("Implementation:", address(impl));
        console2.log("ProxyAdmin:", _proxyAdmin(proxy));
        console2.log("USD3MorphoUnwinder:", unwinder);
        console2.log("Next: put the proxy on USD3's ring-fence bypass list through the 24h timelock");
    }

    function verify(address proxy, address unwinder) external view {
        address impl = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
        _verify(proxy, impl, unwinder);
        console2.log("Implementation:", impl);
    }

    function _verify(address proxy, address impl, address unwinder) private view {
        require(proxy.code.length > 0 && impl.code.length > 0 && unwinder.code.length > 0, "no code");
        require(
            address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT)))) == impl,
            "implementation mismatch"
        );
        require(ProxyAdmin(_proxyAdmin(proxy)).owner() == UPGRADE_TIMELOCK_7D, "proxy admin owner mismatch");

        USD3RedemptionAuction auction = USD3RedemptionAuction(proxy);
        require(address(auction.usd3()) == USD3 && address(auction.usdc()) == USDC, "token mismatch");
        require(auction.owner() == TIMELOCK_24H, "owner mismatch");
        require(auction.borrower() == ORIGINATION, "borrower mismatch");
        require(auction.rootPoster() == SEAL_SAFE, "root poster mismatch");
        require(auction.operator() == _operator(), "operator mismatch");
        require(auction.idleRecipient() == _idleRecipient(), "idle recipient mismatch");
        require(auction.spreadRecipient() == SEAL_SAFE, "spread recipient mismatch");
        require(auction.isSource(unwinder), "unwinder not a source");

        USD3MorphoUnwinder u = USD3MorphoUnwinder(unwinder);
        require(u.auction() == proxy, "unwinder auction mismatch");
        require(u.marketId() == USD3_USDC_MARKET, "unwinder market mismatch");
        require(u.maxDiscountBps() == MAX_DISCOUNT_BPS, "unwinder discount mismatch");
    }

    function _operator() internal pure virtual returns (address) {
        return OPERATOR;
    }

    function _idleRecipient() internal pure virtual returns (address) {
        return SEAL_SAFE;
    }

    function _marketParams() private pure returns (IMorphoBlueMarket.MarketParams memory) {
        return IMorphoBlueMarket.MarketParams({
            loanToken: USDC,
            collateralToken: USD3,
            oracle: USD3_USDC_ORACLE,
            irm: ADAPTIVE_CURVE_IRM,
            lltv: USD3_USDC_LLTV
        });
    }

    function _id(IMorphoBlueMarket.MarketParams memory market) private pure returns (bytes32) {
        return keccak256(abi.encode(market));
    }

    function _proxyAdmin(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT))));
    }
}
