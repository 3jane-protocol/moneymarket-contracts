// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MarketParams} from "../../../../src/interfaces/IMorpho.sol";
import {IHelper} from "../../../../src/interfaces/IHelper.sol";
import {USD3CurveBuyback} from "../../../../src/usd3/USD3CurveBuyback.sol";

interface IUSD3Admin {
    function marketParams() external view returns (MarketParams memory);
    function releaseRingFence(uint256 assets) external;
}

/// @dev ETH_RPC_URL=<archive rpc> FOUNDRY_PROFILE=fork FOUNDRY_EVM_VERSION=cancun \
///        forge test --match-contract USD3CurveBuybackForkTest -vvv
/// Cancun is required: the Aave pool behind waUSDC uses post-Shanghai opcodes.
contract USD3CurveBuybackForkTest is Test {
    uint256 constant FORK_BLOCK = 26658423;

    IERC20 constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 constant USD3 = IERC20(0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc);
    IHelper constant HELPER = IHelper(0x2A66F992bF227D2e50eF19EDD21503C3c4F3f682);
    address constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    uint256 constant USDC_IN = 200_000e6;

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
        deal(address(USDC), address(buyback), USDC_IN);
    }

    /// @dev Lowers the stale ring fence and repays facility debt so USD3 has withdraw capacity for the redemption.
    function _openCapacity() internal {
        vm.prank(TIMELOCK_24H);
        IUSD3Admin(address(USD3)).releaseRingFence(6_738_000e6);

        address payer = makeAddr("payer");
        deal(address(USDC), payer, 250_000e6);
        vm.startPrank(payer);
        USDC.approve(address(HELPER), 250_000e6);
        HELPER.repay(IUSD3Admin(address(USD3)).marketParams(), 250_000e6, FACILITY_BORROWER, "");
        vm.stopPrank();
    }

    function test_execute_buysRedeemsAndKeepsProfit() public {
        _openCapacity();

        vm.prank(executor);
        uint256 usdcOut = buyback.execute(USDC_IN, 160_000e6, 1_000e6);

        assertEq(USDC.balanceOf(address(buyback)), usdcOut, "contract keeps the redemption proceeds");
        assertGe(usdcOut, USDC_IN + 1_000e6, "profit at least minProfit");
        assertEq(USD3.balanceOf(address(buyback)), 0, "all bought USD3 redeemed");
    }

    function test_execute_revertsBelowMinProfit() public {
        _openCapacity();

        vm.prank(executor);
        vm.expectPartialRevert(USD3CurveBuyback.InsufficientProfit.selector);
        buyback.execute(USDC_IN, 0, 100_000e6);
    }

    function test_execute_revertsBelowMinUsd3Out() public {
        _openCapacity();

        vm.prank(executor);
        vm.expectRevert();
        buyback.execute(USDC_IN, 200_000e6, 0);
    }

    function test_execute_revertsWithoutWithdrawCapacity() public {
        vm.prank(executor);
        vm.expectRevert("ERC4626: redeem more than max");
        buyback.execute(USDC_IN, 0, 0);
    }

    function test_execute_onlyExecutor() public {
        vm.prank(stranger);
        vm.expectRevert(USD3CurveBuyback.NotExecutor.selector);
        buyback.execute(USDC_IN, 0, 0);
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
