// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {IMorphoBlueLooper} from "./USD3RedemptionAuctionFork.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {IUSD3} from "../../../../src/usd3/interfaces/IUSD3.sol";
import {USD3RedemptionAuctionV2} from "../../../../src/usd3/USD3RedemptionAuctionV2.sol";
import {USD3MorphoUnwinder} from "../../../../src/usd3/USD3MorphoUnwinder.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @dev Foundry cheatcode not yet declared in the pinned forge-std `Vm`.
interface IVmEvmVersionV2 {
    function setEvmVersion(string calldata evm) external;
}

/**
 * @title USD3RedemptionAuctionV2ForkTest
 * @notice Runs an epoch-1-shaped round (one 1,879,970 USD3 Morpho loop plus wallet allocations) through V2 against the
 * live USD3 proxy (upgraded to the current implementation) and the live Morpho Blue singleton, which also lends the
 * flash loans. The auction is never funded, the ring fence sits above USD3's drawable cash, and the auction is on the
 * bypass list, so claims draw USD3's fenced cash while ordinary holders can withdraw nothing.
 */
contract USD3RedemptionAuctionV2ForkTest is MainnetForkBase {
    USD3RedemptionAuctionV2 internal auction;
    USD3MorphoUnwinder internal unwinder;
    IERC20 internal usd3 = IERC20(USD3_PROXY);
    IUSD3 internal vault = IUSD3(USD3_PROXY);

    address internal admin = makeAddr("usd3-v2-fork-admin");
    address internal poster = makeAddr("usd3-v2-fork-root-poster");
    address internal spreadRecipient = makeAddr("usd3-v2-fork-spread");
    address internal cashProbe = makeAddr("usd3-v2-fork-cash-probe");

    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant USD3_USDC_ORACLE = 0x68b4c2B2b2e245AB54a3bD55DfD5A9d84f029C06;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    uint16 internal constant MAX_LOOPER_DISCOUNT = 800;
    uint256 internal constant RING_FENCED_LIQUIDITY_SLOT = 65;
    uint64 internal constant ROUND = 1;

    uint256 internal constant BIG_LOOP = 1_879_970e6;
    uint256 internal constant WALLET = 400_000e6;
    uint256 internal constant WALLETS = 3;

    address[] internal holders;
    uint256[] internal shares;
    uint16[] internal discounts;
    address[] internal sources;
    bytes32[] internal leaves;

    function setUp() public override {
        super.setUp();
        if (!isForkTest) return;
        // USD3 withdrawals unwrap through Aave, whose live Pool uses Cancun opcodes; the fork profile defaults to
        // Shanghai.
        IVmEvmVersionV2(address(vm)).setEvmVersion("cancun");

        _upgradeUsd3ToCurrent();
        vm.prank(ITokenizedStrategy(USD3_PROXY).keeper());
        ITokenizedStrategy(USD3_PROXY).report();

        address implementation = address(new USD3RedemptionAuctionV2(USD3_PROXY, USDC, MORPHO_BLUE));
        auction = USD3RedemptionAuctionV2(
            address(
                new TransparentUpgradeableProxy(
                    implementation,
                    makeAddr("usd3-v2-fork-proxy-owner"),
                    abi.encodeCall(
                        USD3RedemptionAuctionV2.initialize, (admin, poster, spreadRecipient, type(uint256).max)
                    )
                )
            )
        );
        unwinder = new USD3MorphoUnwinder(address(auction), MORPHO_BLUE, _marketParams(), MAX_LOOPER_DISCOUNT);
        vm.prank(admin);
        auction.setSource(address(unwinder), true);
        vm.startPrank(ITokenizedStrategy(USD3_PROXY).management());
        USD3(USD3_PROXY).setRingFenceBypass(address(auction), true);
        USD3(USD3_PROXY).setRingFenceBypass(cashProbe, true);
        vm.stopPrank();
    }

    function test_fork_epoch1RoundClearsWithNoFunding_bigLoopLast() public requiresFork {
        _run(false);
    }

    function test_fork_epoch1RoundClearsWithNoFunding_bigLoopFirst() public requiresFork {
        _run(true);
    }

    function _run(bool bigLoopFirst) internal {
        address bigLooper = _openLoop(makeAddr("usd3-v2-fork-big-looper"), BIG_LOOP);
        _push(bigLooper, BIG_LOOP, 50, address(unwinder));
        for (uint256 i; i < WALLETS; ++i) {
            address holder = makeAddr(string.concat("usd3-v2-fork-holder-", vm.toString(i)));
            deal(USD3_PROXY, holder, WALLET, true);
            vm.prank(holder);
            usd3.approve(address(auction), WALLET);
            _push(holder, WALLET, uint16(100 + 50 * i), address(0));
        }

        uint256 total;
        for (uint256 i; i < holders.length; ++i) {
            total += auction.quote(shares[i], discounts[i]);
        }
        _ensureDrawableCash(total);
        _fenceAboveCash();

        bytes32 root = _root();
        vm.prank(poster);
        auction.openRound(ROUND, root, uint64(block.timestamp + 2 days));

        uint256 cashBefore = _drawableCash();
        uint256 morphoBefore = IERC20(USDC).balanceOf(MORPHO_BLUE);
        uint256 n = holders.length;
        for (uint256 k; k < n; ++k) {
            uint256 i = bigLoopFirst ? k : (k + 1) % n;
            vm.prank(holders[i]);
            uint256 payout = auction.claim(ROUND, shares[i], discounts[i], sources[i], _proof(i));
            assertEq(payout, auction.quote(shares[i], discounts[i]));
            assertEq(IERC20(USDC).balanceOf(address(auction)), 0, "auction never holds USDC");
            assertEq(vault.availableWithdrawLimit(address(1)), 0, "holders stay fenced out");
            // Claims land in separate blocks: several USD3 withdrawals in one block can trip its pending-loss
            // predicate through rounding until interest accrues.
            vm.roll(block.number + 1);
            vm.warp(block.timestamp + 12);
        }

        (, uint128 borrowShares, uint128 collateral) =
            IMorphoBlueLooper(MORPHO_BLUE).position(unwinder.marketId(), bigLooper);
        assertEq(borrowShares, 0, "big loop's debt repaid");
        assertEq(collateral, 0, "big loop unwound");
        assertApproxEqRel(cashBefore - _drawableCash(), total, 1e14, "USD3 cash paid the payouts");
        assertGe(IERC20(USDC).balanceOf(MORPHO_BLUE), morphoBefore, "flash loans repaid");
        uint256 spread = usd3.balanceOf(address(auction));
        assertGt(spread, 0, "spread accrued as USD3");
        auction.sweepSpread();
        assertEq(usd3.balanceOf(spreadRecipient), spread);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _push(address holder, uint256 amount, uint16 discountBps, address source) internal {
        holders.push(holder);
        shares.push(amount);
        discounts.push(discountBps);
        sources.push(source);
        leaves.push(auction.leaf(ROUND, holder, amount, discountBps, source));
    }

    /// @dev A looper with `amount` USD3 posted on the live USD3/USDC market at 74% LTV, as the epoch-1 loop was, who
    /// has authorized the unwinder. Adds lender liquidity first so the borrow fits whatever utilization the market is
    /// at.
    function _openLoop(address looper, uint256 amount) internal returns (address) {
        IMorphoBlueLooper morpho = IMorphoBlueLooper(MORPHO_BLUE);
        IMorphoBlueMarket.MarketParams memory p = _marketParams();
        address lender = makeAddr("usd3-v2-fork-lender");
        dealUSDC(lender, 5_000_000e6);
        vm.startPrank(lender);
        IERC20(USDC).approve(MORPHO_BLUE, type(uint256).max);
        morpho.supply(p, 5_000_000e6, 0, lender, "");
        vm.stopPrank();

        deal(USD3_PROXY, looper, amount, true);
        vm.startPrank(looper);
        usd3.approve(MORPHO_BLUE, amount);
        morpho.supplyCollateral(p, amount, looper, "");
        morpho.borrow(p, auction.quote(amount, 0) * 74 / 100, 0, looper, looper);
        morpho.setAuthorization(address(unwinder), true);
        vm.stopPrank();
        return looper;
    }

    /// @dev Tops USD3's drawable cash up to `needed` plus headroom with a deposit, if the fork block has less.
    function _ensureDrawableCash(uint256 needed) internal {
        uint256 target = needed + needed / 10;
        uint256 cash = _drawableCash();
        if (cash >= target) return;
        address depositor = makeAddr("usd3-v2-fork-depositor");
        vm.prank(ITokenizedStrategy(USD3_PROXY).management());
        USD3(USD3_PROXY).setSupplyCapExempt(depositor, true);
        dealUSDC(depositor, target - cash);
        vm.startPrank(depositor);
        IERC20(USDC).approve(USD3_PROXY, target - cash);
        ITokenizedStrategy(USD3_PROXY).deposit(target - cash, depositor);
        vm.stopPrank();
        assertGe(_drawableCash(), needed, "drawable cash covers the round");
    }

    /// @dev Writes the fence 2,450,066 USDC above USD3's drawable cash, the gap on mainnet when epoch 1 opened.
    function _fenceAboveCash() internal {
        uint256 fence = _drawableCash() + 2_450_066e6;
        vm.store(USD3_PROXY, bytes32(RING_FENCED_LIQUIDITY_SLOT), bytes32(fence));
        assertEq(USD3(USD3_PROXY).ringFencedLiquidity(), fence, "fence slot");
        assertEq(vault.availableWithdrawLimit(address(1)), 0, "holders are fenced out");
    }

    function _drawableCash() internal view returns (uint256) {
        return vault.availableWithdrawLimit(cashProbe);
    }

    function _up(bytes32[] memory layer) internal pure returns (bytes32[] memory next) {
        next = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i; i < next.length; ++i) {
            if (2 * i + 1 == layer.length) {
                next[i] = layer[2 * i];
            } else {
                (bytes32 a, bytes32 b) = layer[2 * i] < layer[2 * i + 1]
                    ? (layer[2 * i], layer[2 * i + 1])
                    : (layer[2 * i + 1], layer[2 * i]);
                next[i] = keccak256(abi.encodePacked(a, b));
            }
        }
    }

    function _root() internal view returns (bytes32) {
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = _up(layer);
        }
        return layer[0];
    }

    function _proof(uint256 index) internal view returns (bytes32[] memory proof) {
        bytes32[] memory layer = leaves;
        bytes32[] memory buf = new bytes32[](32);
        uint256 n;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) buf[n++] = layer[sibling];
            layer = _up(layer);
            index /= 2;
        }
        proof = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            proof[i] = buf[i];
        }
    }

    function _marketParams() internal pure returns (IMorphoBlueMarket.MarketParams memory) {
        return IMorphoBlueMarket.MarketParams({
            loanToken: USDC,
            collateralToken: USD3_PROXY,
            oracle: USD3_USDC_ORACLE,
            irm: ADAPTIVE_CURVE_IRM,
            lltv: 0.915e18
        });
    }

    function _upgradeUsd3ToCurrent() internal {
        USD3 newImplementation = new USD3();
        address proxyAdmin = address(uint160(uint256(vm.load(USD3_PROXY, ERC1967Utils.ADMIN_SLOT))));
        vm.prank(ProxyAdmin(proxyAdmin).owner());
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(USD3_PROXY), address(newImplementation), "");
    }
}
