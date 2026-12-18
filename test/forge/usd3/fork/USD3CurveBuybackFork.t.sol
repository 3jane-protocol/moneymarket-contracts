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
import {USD3CurveBuyback} from "../../../../src/usd3/USD3CurveBuyback.sol";

interface IUSD3Admin {
    function marketParams() external view returns (MarketParams memory);
    function releaseRingFence(uint256 assets) external;
    function ringFencedLiquidity() external view returns (uint256);
    function availableWithdrawLimit(address owner) external view returns (uint256);
}

/// @dev ETH_RPC_URL=<archive rpc> FOUNDRY_PROFILE=fork FOUNDRY_EVM_VERSION=cancun \
///        forge test --match-contract USD3CurveBuybackForkTest -vvv
/// Cancun is required: the Aave pool behind waUSDC uses post-Shanghai opcodes.
contract USD3CurveBuybackForkTest is Test {
    uint256 constant FORK_BLOCK = 26658423;

    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 constant USD3 = IERC20(0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc);
    IMorpho constant MORPHO = IMorpho(0xDe6e08ac208088cc62812Ba30608D852c6B0EcBc);
    address constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address constant UPGRADE_TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    address constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    uint256 constant USDC_IN = 200_000e6;
    /// @dev Covers the buy plus the computed repay, which is at most the redemption value (~usdcIn + spread).
    uint256 constant FUNDING = 410_000e6;

    USD3CurveBuyback buyback;
    address executor = makeAddr("executor");
    address stranger = makeAddr("stranger");

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) rpc = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);

        USD3CurveBuyback impl = new USD3CurveBuyback();
        buyback = USD3CurveBuyback(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    UPGRADE_TIMELOCK_7D,
                    abi.encodeCall(USD3CurveBuyback.initialize, (TIMELOCK_24H, executor))
                )
            )
        );
        deal(address(USDC), address(buyback), FUNDING);
    }

    /// @dev Lowers the stale ring fence to exactly the cash USD3 can draw, so withdraw capacity is 0 until the repay.
    function _releaseFence() internal {
        IUSD3Admin usd3 = IUSD3Admin(address(USD3));
        uint256 fence = usd3.ringFencedLiquidity();

        // Measure drawable cash: with no fence (and zero floors) withdraw capacity equals it.
        uint256 snap = vm.snapshotState();
        vm.prank(TIMELOCK_24H);
        usd3.releaseRingFence(fence);
        uint256 cash = usd3.availableWithdrawLimit(address(0));
        vm.revertToState(snap);

        vm.prank(TIMELOCK_24H);
        usd3.releaseRingFence(fence - cash);
        assertEq(usd3.ringFencedLiquidity(), cash, "fence equals drawable cash");
        assertEq(usd3.availableWithdrawLimit(address(0)), 0, "no withdraw capacity before the repay");
    }

    function _facilityBorrowShares() internal view returns (uint256) {
        Id id = MarketParamsLib.id(IUSD3Admin(address(USD3)).marketParams());
        return MORPHO.position(id, FACILITY_BORROWER).borrowShares;
    }

    function test_execute_repaysExactShortfallAndKeepsProfit() public {
        _releaseFence();
        uint256 sharesBefore = _facilityBorrowShares();

        vm.recordLogs();
        vm.prank(executor);
        uint256 usdcOut = buyback.execute(USDC_IN, 1_000e6);
        uint256 repaid = _repaidFromLogs();

        assertLt(_facilityBorrowShares(), sharesBefore, "facility debt repaid");
        assertApproxEqAbs(repaid, usdcOut, 2_000, "repay sized to the redemption");
        assertEq(USDC.balanceOf(address(buyback)), FUNDING - USDC_IN - repaid + usdcOut, "proceeds kept");
        assertGe(usdcOut, USDC_IN + 1_000e6, "profit at least minProfit");
        assertEq(USD3.balanceOf(address(buyback)), 0, "all bought USD3 redeemed");
        assertLe(IUSD3Admin(address(USD3)).availableWithdrawLimit(address(0)), 2_000, "no capacity left for others");
    }

    function test_execute_usesExistingCapacityWithoutRepay() public {
        IUSD3Admin usd3 = IUSD3Admin(address(USD3));
        uint256 fence = usd3.ringFencedLiquidity();
        vm.prank(TIMELOCK_24H);
        usd3.releaseRingFence(fence);
        uint256 sharesBefore = _facilityBorrowShares();

        vm.prank(executor);
        uint256 usdcOut = buyback.execute(USDC_IN, 1_000e6);

        assertEq(_facilityBorrowShares(), sharesBefore, "no repay needed");
        assertEq(USDC.balanceOf(address(buyback)), FUNDING - USDC_IN + usdcOut, "proceeds kept");
    }

    function _repaidFromLogs() internal returns (uint256 repaid) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(buyback) && logs[i].topics[0] == USD3CurveBuyback.Bought.selector) {
                (repaid,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
            }
        }
    }

    function test_execute_revertsBelowMinProfit() public {
        _releaseFence();

        vm.prank(executor);
        vm.expectPartialRevert(USD3CurveBuyback.InsufficientProfit.selector);
        buyback.execute(USDC_IN, 100_000e6);
    }

    /// @dev With the stale 9.8M fence in place, repaying the redemption value cannot clear the gap to cash.
    function test_execute_revertsWithoutFenceRelease() public {
        vm.prank(executor);
        vm.expectRevert("ERC4626: redeem more than max");
        buyback.execute(USDC_IN, 0);
    }

    function test_execute_onlyExecutor() public {
        vm.prank(stranger);
        vm.expectRevert(USD3CurveBuyback.NotExecutor.selector);
        buyback.execute(USDC_IN, 0);
    }

    function test_ownerFunctions_onlyOwner() public {
        vm.startPrank(executor);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.setExecutor(stranger);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.withdraw(USDC, executor, 1);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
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
        address newImpl = address(new USD3CurveBuyback());

        vm.prank(TIMELOCK_24H);
        vm.expectRevert();
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(buyback)), newImpl, "");

        vm.prank(UPGRADE_TIMELOCK_7D);
        admin.upgradeAndCall(ITransparentUpgradeableProxy(address(buyback)), newImpl, "");
        assertEq(address(uint160(uint256(vm.load(address(buyback), ERC1967Utils.IMPLEMENTATION_SLOT)))), newImpl);
        assertEq(buyback.owner(), TIMELOCK_24H, "state survives the upgrade");
    }

    function test_implementationCannotBeInitialized() public {
        USD3CurveBuyback impl = new USD3CurveBuyback();
        vm.expectRevert();
        impl.initialize(stranger, stranger);
    }
}
