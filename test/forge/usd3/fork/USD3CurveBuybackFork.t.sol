// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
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
    address constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    uint256 constant USDC_IN = 200_000e6;
    /// @dev Must exceed the redemption value (~usdcIn + spread), since the fence starts level with cash.
    uint256 constant REPAY = 210_000e6;

    USD3CurveBuyback buyback;
    address executor = makeAddr("executor");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), FORK_BLOCK);

        USD3CurveBuyback impl = new USD3CurveBuyback();
        buyback = USD3CurveBuyback(
            address(
                new ERC1967Proxy(address(impl), abi.encodeCall(USD3CurveBuyback.initialize, (TIMELOCK_24H, executor)))
            )
        );
        deal(address(USDC), address(buyback), REPAY + USDC_IN);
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

    function test_execute_repaysBuysRedeemsAndKeepsProfit() public {
        _releaseFence();
        uint256 sharesBefore = _facilityBorrowShares();

        vm.prank(executor);
        uint256 usdcOut = buyback.execute(REPAY, USDC_IN, 160_000e6, 1_000e6);

        assertLt(_facilityBorrowShares(), sharesBefore, "facility debt repaid");
        assertEq(USDC.balanceOf(address(buyback)), usdcOut, "repay spent, redemption proceeds kept");
        assertGe(usdcOut, USDC_IN + 1_000e6, "profit at least minProfit");
        assertEq(USD3.balanceOf(address(buyback)), 0, "all bought USD3 redeemed");
    }

    function test_execute_revertsBelowMinProfit() public {
        _releaseFence();

        vm.prank(executor);
        vm.expectPartialRevert(USD3CurveBuyback.InsufficientProfit.selector);
        buyback.execute(REPAY, USDC_IN, 0, 100_000e6);
    }

    function test_execute_revertsBelowMinUsd3Out() public {
        _releaseFence();

        vm.prank(executor);
        vm.expectRevert();
        buyback.execute(REPAY, USDC_IN, 200_000e6, 0);
    }

    function test_execute_revertsWithoutRepay() public {
        _releaseFence();

        vm.prank(executor);
        vm.expectRevert("ERC4626: redeem more than max");
        buyback.execute(0, USDC_IN, 0, 0);
    }

    function test_execute_onlyExecutor() public {
        vm.prank(stranger);
        vm.expectRevert(USD3CurveBuyback.NotExecutor.selector);
        buyback.execute(REPAY, USDC_IN, 0, 0);
    }

    function test_ownerFunctions_onlyOwner() public {
        vm.startPrank(executor);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.setExecutor(stranger);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.withdraw(USDC, executor, 1);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.transferOwnership(executor);
        vm.expectRevert(USD3CurveBuyback.NotOwner.selector);
        buyback.upgradeToAndCall(address(new USD3CurveBuyback()), "");
        vm.stopPrank();
    }

    function test_owner_setsExecutorWithdrawsAndUpgrades() public {
        vm.startPrank(TIMELOCK_24H);
        buyback.setExecutor(stranger);
        buyback.withdraw(USDC, TIMELOCK_24H, USDC_IN);
        buyback.upgradeToAndCall(address(new USD3CurveBuyback()), "");
        vm.stopPrank();

        assertEq(buyback.executor(), stranger);
        assertEq(USDC.balanceOf(TIMELOCK_24H), USDC_IN);
        assertEq(buyback.owner(), TIMELOCK_24H, "state survives the upgrade");
    }

    function test_implementationCannotBeInitialized() public {
        USD3CurveBuyback impl = new USD3CurveBuyback();
        vm.expectRevert();
        impl.initialize(stranger, stranger);
    }
}
