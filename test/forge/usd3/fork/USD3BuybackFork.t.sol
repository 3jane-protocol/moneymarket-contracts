// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.22;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {IMorpho, Id, MarketParams} from "../../../../src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../../../../src/libraries/MarketParamsLib.sol";
import {USD3Buyback} from "../../../../src/usd3/USD3Buyback.sol";
import {USD3 as USD3Strategy} from "../../../../src/usd3/USD3.sol";

interface IUSD3Admin {
    function marketParams() external view returns (MarketParams memory);
    function releaseRingFence(uint256 assets) external;
    function ringFencedLiquidity() external view returns (uint256);
    function availableWithdrawLimit(address owner) external view returns (uint256);
    function setRingFenceBypass(address account, bool enabled) external;
}

interface IVmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

interface IFraxCustodian {
    function deposit(uint256 assets, address receiver) external returns (uint256);
}

interface ICurvePool {
    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy) external returns (uint256);
}

/// @dev ETH_RPC_URL=<archive rpc> FOUNDRY_PROFILE=fork forge test --match-contract USD3BuybackForkTest -vvv
/// USD3 is upgraded to the current implementation and the buyback is on its ring-fence bypass list. The fork block's
/// live fence (9.8M) sits far above USD3's drawable cash (~3.1M), so ordinary holders can withdraw nothing and the
/// buyback trades through the bypass.
contract USD3BuybackForkTest is Test {
    uint256 constant FORK_BLOCK = 26659742;

    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 constant USD3 = IERC20(0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc);
    IERC20 constant FRXUSD = IERC20(0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29);
    IERC20 constant CRVUSD = IERC20(0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E);
    IMorpho constant MORPHO = IMorpho(0xDe6e08ac208088cc62812Ba30608D852c6B0EcBc);
    address constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    address constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    address constant FRAX_CUSTODIAN = 0x4F95C5bA0C7c69FB2f9340E190cCeE890B3bd87c;
    address constant FRXUSD_USD3_POOL = 0x7BA89Bc658c07569cfa6d7947adAA80181a24568;
    address constant USDC_CRVUSD_POOL = 0x4DEcE678ceceb27446b35C672dC7d61F30bAD69E;
    address constant FRXUSD_CRVUSD_POOL = 0x13e12BB0E6A2f1A3d6901a59a9d585e89A6243e1;

    uint256 constant USDC_IN = 200_000e6;
    /// @dev Covers the buy plus the computed repay, which is at most the redemption value (~usdcIn + spread).
    uint256 constant FUNDING = 410_000e6;

    USD3Buyback buyback;
    address executor = makeAddr("executor");
    address stranger = makeAddr("stranger");
    address cashProbe = makeAddr("cashProbe");
    IUSD3Admin usd3Admin = IUSD3Admin(address(USD3));

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) rpc = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);
        // The Aave pool behind waUSDC uses Cancun opcodes; the fork profile defaults to Shanghai.
        IVmEvmVersion(address(vm)).setEvmVersion("cancun");
        _upgradeUsd3ToCurrent();

        address[] memory targets = new address[](2);
        targets[0] = FRAX_CUSTODIAN;
        targets[1] = FRXUSD_USD3_POOL;

        USD3Buyback impl = new USD3Buyback();
        buyback = USD3Buyback(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    UPGRADE_TIMELOCK_7D,
                    abi.encodeCall(USD3Buyback.initialize, (TIMELOCK_24H, executor, targets))
                )
            )
        );
        deal(address(USDC), address(buyback), FUNDING);

        // USD3 management is the 24h timelock.
        vm.startPrank(TIMELOCK_24H);
        usd3Admin.setRingFenceBypass(address(buyback), true);
        usd3Admin.setRingFenceBypass(cashProbe, true);
        vm.stopPrank();
        assertGt(usd3Admin.ringFencedLiquidity(), _drawableCash(), "live fence above drawable cash");
        assertEq(usd3Admin.availableWithdrawLimit(stranger), 0, "holders are fenced out");
    }

    function _upgradeUsd3ToCurrent() internal {
        address proxyAdmin = address(uint160(uint256(vm.load(address(USD3), ERC1967Utils.ADMIN_SLOT))));
        address newImpl = address(new USD3Strategy());
        vm.prank(ProxyAdmin(proxyAdmin).owner());
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(address(USD3)), newImpl, "");
    }

    /// @dev USD3's drawable cash for a bypassed owner: the fence is not subtracted, the floors are.
    function _drawableCash() internal view returns (uint256) {
        return usd3Admin.availableWithdrawLimit(cashProbe);
    }

    /// @dev A trade repays at least the cash its redemption takes, so the cash the fence reserves is still there and
    /// ordinary holders stay fenced out.
    function _assertFencedCashUntouched(uint256 drawableBefore) internal view {
        assertGe(_drawableCash(), drawableBefore, "trade never spends fenced cash");
        assertLe(_drawableCash(), drawableBefore + 2_000, "trade leaves at most its rounding buffer");
        assertEq(usd3Admin.availableWithdrawLimit(stranger), 0, "holders are still fenced out");
    }

    /// @dev Frax mints frxUSD 1:1 for USDC, then Curve swaps frxUSD -> USD3.
    function _fraxRoute(uint256 usdcIn) internal view returns (USD3Buyback.Call[] memory calls) {
        uint256 frxUsd = usdcIn * 1e12;
        calls = new USD3Buyback.Call[](2);
        calls[0] = USD3Buyback.Call(
            FRAX_CUSTODIAN, USDC, usdcIn, abi.encodeCall(IFraxCustodian.deposit, (usdcIn, address(buyback)))
        );
        calls[1] = USD3Buyback.Call(
            FRXUSD_USD3_POOL, FRXUSD, frxUsd, abi.encodeCall(ICurvePool.exchange, (int128(0), int128(1), frxUsd, 0))
        );
    }

    function _facilityBorrowShares() internal view returns (uint256) {
        Id id = MarketParamsLib.id(IUSD3Admin(address(USD3)).marketParams());
        return MORPHO.position(id, FACILITY_BORROWER).borrowShares;
    }

    function _boughtFromLogs() internal returns (uint256 spent, uint256 repaid) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(buyback) && logs[i].topics[0] == USD3Buyback.Bought.selector) {
                (spent,, repaid,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
            }
        }
    }

    function test_execute_fraxRoute_repaysRedemptionValueAndKeepsProfit() public {
        uint256 sharesBefore = _facilityBorrowShares();
        uint256 drawableBefore = _drawableCash();

        vm.recordLogs();
        vm.prank(executor);
        uint256 usdcOut = buyback.execute(_fraxRoute(USDC_IN), USDC_IN, 1_000e6);
        (uint256 spent, uint256 repaid) = _boughtFromLogs();

        assertEq(spent, USDC_IN, "spent the buy amount");
        assertLt(_facilityBorrowShares(), sharesBefore, "facility debt repaid");
        assertApproxEqAbs(repaid, usdcOut, 2_000, "repay sized to the redemption");
        assertEq(USDC.balanceOf(address(buyback)), FUNDING - USDC_IN - repaid + usdcOut, "proceeds kept");
        assertGe(usdcOut, USDC_IN + 1_000e6, "profit at least minProfit");
        assertEq(USD3.balanceOf(address(buyback)), 0, "all bought USD3 redeemed");
        _assertFencedCashUntouched(drawableBefore);
        assertEq(USDC.allowance(address(buyback), FRAX_CUSTODIAN), 0, "approval reset");
        assertEq(FRXUSD.allowance(address(buyback), FRXUSD_USD3_POOL), 0, "approval reset");
    }

    /// @dev A different route needs only allowlisted targets and calldata, no upgrade.
    function test_execute_crvUsdRoute_afterAllowlisting() public {
        uint256 drawableBefore = _drawableCash();
        vm.startPrank(TIMELOCK_24H);
        buyback.setAllowedTarget(USDC_CRVUSD_POOL, true);
        buyback.setAllowedTarget(FRXUSD_CRVUSD_POOL, true);
        vm.stopPrank();

        uint256 crvUsd = 200_300e18; // under the ~200.47k quote
        uint256 frxUsd = 199_400e18; // under the ~199.6k quote
        USD3Buyback.Call[] memory calls = new USD3Buyback.Call[](3);
        calls[0] = USD3Buyback.Call(
            USDC_CRVUSD_POOL,
            USDC,
            USDC_IN,
            abi.encodeCall(ICurvePool.exchange, (int128(0), int128(1), USDC_IN, crvUsd))
        );
        calls[1] = USD3Buyback.Call(
            FRXUSD_CRVUSD_POOL,
            CRVUSD,
            crvUsd,
            abi.encodeCall(ICurvePool.exchange, (int128(1), int128(0), crvUsd, frxUsd))
        );
        calls[2] = USD3Buyback.Call(
            FRXUSD_USD3_POOL, FRXUSD, frxUsd, abi.encodeCall(ICurvePool.exchange, (int128(0), int128(1), frxUsd, 0))
        );

        vm.prank(executor);
        uint256 usdcOut = buyback.execute(calls, USDC_IN, 500e6);
        assertGe(usdcOut, USDC_IN + 500e6, "profit at least minProfit");
        assertEq(USD3.balanceOf(address(buyback)), 0, "all bought USD3 redeemed");
        _assertFencedCashUntouched(drawableBefore);
    }

    /// @dev Open withdraw capacity is never used in place of the repay, so the trade adds back the cash it takes even
    /// when the fence is released.
    function test_execute_repaysEvenWithOpenCapacity() public {
        uint256 fence = usd3Admin.ringFencedLiquidity();
        vm.prank(TIMELOCK_24H);
        usd3Admin.releaseRingFence(fence);
        uint256 sharesBefore = _facilityBorrowShares();
        uint256 drawableBefore = _drawableCash();

        vm.recordLogs();
        vm.prank(executor);
        uint256 usdcOut = buyback.execute(_fraxRoute(USDC_IN), USDC_IN, 1_000e6);
        (, uint256 repaid) = _boughtFromLogs();

        assertLt(_facilityBorrowShares(), sharesBefore, "facility debt repaid");
        assertApproxEqAbs(repaid, usdcOut, 2_000, "repay sized to the redemption");
        assertGe(_drawableCash(), drawableBefore, "trade never spends existing cash");
    }

    function test_execute_revertsBelowMinProfit() public {
        USD3Buyback.Call[] memory calls = _fraxRoute(USDC_IN);

        vm.prank(executor);
        vm.expectPartialRevert(USD3Buyback.InsufficientProfit.selector);
        buyback.execute(calls, USDC_IN, 100_000e6);
    }

    function test_execute_revertsAboveMaxUsdcIn() public {
        USD3Buyback.Call[] memory calls = _fraxRoute(USDC_IN);

        vm.prank(executor);
        vm.expectPartialRevert(USD3Buyback.ExceedsMaxUsdcIn.selector);
        buyback.execute(calls, USDC_IN - 1, 0);
    }

    function test_execute_revertsOnTargetNotAllowed() public {
        USD3Buyback.Call[] memory calls = new USD3Buyback.Call[](1);
        calls[0] = USD3Buyback.Call(USDC_CRVUSD_POOL, USDC, USDC_IN, "");

        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(USD3Buyback.TargetNotAllowed.selector, USDC_CRVUSD_POOL));
        buyback.execute(calls, USDC_IN, 0);
    }

    /// @dev Minting frxUSD to someone else spends the USDC but buys no USD3, so the trade reverts.
    function test_execute_revertsWhenRouteSendsProceedsElsewhere() public {
        USD3Buyback.Call[] memory calls = new USD3Buyback.Call[](1);
        calls[0] = USD3Buyback.Call(
            FRAX_CUSTODIAN, USDC, USDC_IN, abi.encodeCall(IFraxCustodian.deposit, (USDC_IN, stranger))
        );

        vm.prank(executor);
        vm.expectRevert();
        buyback.execute(calls, USDC_IN, 0);
        assertEq(USDC.balanceOf(address(buyback)), FUNDING, "nothing lost");
    }

    /// @dev Off the bypass list, the 9.8M fence blocks the redemption: repaying the redemption value cannot clear the
    /// gap to cash.
    function test_execute_revertsWithoutBypass() public {
        vm.prank(TIMELOCK_24H);
        usd3Admin.setRingFenceBypass(address(buyback), false);
        USD3Buyback.Call[] memory calls = _fraxRoute(USDC_IN);

        vm.prank(executor);
        vm.expectRevert("ERC4626: redeem more than max");
        buyback.execute(calls, USDC_IN, 0);
    }

    /// @dev The bypass also covers anyone the buyback approves for its USD3, so a route can never approve USD3.
    function test_execute_rejectsUsd3Approval() public {
        USD3Buyback.Call[] memory calls = new USD3Buyback.Call[](1);
        calls[0] = USD3Buyback.Call(FRXUSD_USD3_POOL, USD3, 1, "");

        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(USD3Buyback.InvalidApproveToken.selector, address(USD3)));
        buyback.execute(calls, USDC_IN, 0);
    }

    function test_execute_onlyExecutor() public {
        USD3Buyback.Call[] memory calls = _fraxRoute(USDC_IN);

        vm.prank(stranger);
        vm.expectRevert(USD3Buyback.NotExecutor.selector);
        buyback.execute(calls, USDC_IN, 0);
    }

    function test_setAllowedTarget_rejectsTokensHelperAndSelf() public {
        address[5] memory bad = [address(0), address(USDC), address(USD3), address(buyback.HELPER()), address(buyback)];
        vm.startPrank(TIMELOCK_24H);
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(USD3Buyback.InvalidTarget.selector, bad[i]));
            buyback.setAllowedTarget(bad[i], true);
        }
        vm.stopPrank();
    }

    function test_ownerFunctions_onlyOwner() public {
        vm.startPrank(executor);
        vm.expectRevert(USD3Buyback.NotOwner.selector);
        buyback.setExecutor(stranger);
        vm.expectRevert(USD3Buyback.NotOwner.selector);
        buyback.setAllowedTarget(USDC_CRVUSD_POOL, true);
        vm.expectRevert(USD3Buyback.NotOwner.selector);
        buyback.withdraw(USDC, executor, 1);
        vm.expectRevert(USD3Buyback.NotOwner.selector);
        buyback.transferOwnership(executor);
        vm.stopPrank();
    }

    function test_owner_setsExecutorAndWithdraws() public {
        vm.startPrank(TIMELOCK_24H);
        buyback.setExecutor(stranger);
        buyback.withdraw(USDC, TIMELOCK_24H, USDC_IN);
        vm.stopPrank();

        assertEq(buyback.executor(), stranger);
        assertEq(USDC.balanceOf(TIMELOCK_24H), USDC_IN);
    }

    function test_upgrade_onlyThroughProxyAdminOwnedBy7dTimelock() public {
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(address(buyback), ERC1967Utils.ADMIN_SLOT)))));
        assertEq(admin.owner(), UPGRADE_TIMELOCK_7D, "ProxyAdmin owned by the 7d timelock");
        address newImpl = address(new USD3Buyback());

        vm.prank(TIMELOCK_24H);
        vm.expectRevert();
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(buyback)), newImpl, "");

        vm.prank(UPGRADE_TIMELOCK_7D);
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(buyback)), newImpl, "");
        assertEq(address(uint160(uint256(vm.load(address(buyback), ERC1967Utils.IMPLEMENTATION_SLOT)))), newImpl);
        assertEq(buyback.owner(), TIMELOCK_24H, "state survives the upgrade");
        assertTrue(buyback.allowedTarget(FRAX_CUSTODIAN), "allowlist survives the upgrade");
    }

    function test_implementationCannotBeInitialized() public {
        USD3Buyback impl = new USD3Buyback();
        vm.expectRevert();
        impl.initialize(stranger, stranger, new address[](0));
    }
}
