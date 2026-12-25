// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {IUSD3} from "../../../../src/usd3/interfaces/IUSD3.sol";
import {Id} from "../../../../src/interfaces/IMorpho.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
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

/// @dev Morpho Blue entrypoints the fork test uses to open a looped position and authorize the unwinder.
interface IMorphoBlueLooper is IMorphoBlueMarket {
    function supply(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, bytes calldata data)
        external
        returns (uint256, uint256);
    function supplyCollateral(MarketParams calldata p, uint256 assets, address onBehalf, bytes calldata data) external;
    function borrow(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256);
    function setAuthorization(address authorized, bool newIsAuthorized) external;
}

/// @dev MorphoCredit position read (Id is a bytes32 user-defined value type, ABI-identical to bytes32).
interface IMorphoCreditPosition {
    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);
}

/// @dev Foundry cheatcode not yet declared in the pinned forge-std `Vm`.
interface IVmEvmVersion {
    function setEvmVersion(string calldata evm) external;
}

/**
 * @title USD3RedemptionAuctionForkTest
 * @notice Opens a round and claims allocations against the live USD3 proxy (upgraded to the current implementation),
 * MorphoCredit, the production Helper and the origination account's real debt, plus a looper on the live Morpho Blue
 * USD3/USDC market. The ring fence sits above USD3's drawable cash and the auction is on USD3's ring-fence bypass
 * list, so claims go through while ordinary holders can withdraw nothing.
 */
contract USD3RedemptionAuctionForkTest is MainnetForkBase {
    USD3RedemptionAuction internal auction;
    USD3MorphoUnwinder internal unwinder;
    IERC20 internal usd3 = IERC20(USD3_PROXY);
    IUSD3 internal vault = IUSD3(USD3_PROXY);

    address internal admin = makeAddr("usd3-redemption-fork-admin");
    address internal poster = makeAddr("usd3-redemption-fork-root-poster");
    // The protocol origination account: the borrower each claim's repayment is applied to.
    address internal constant ORIGINATION = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;
    uint256 internal constant HOLDING = 1_000_000e6;
    uint16 internal constant DISCOUNT = 200;
    // The unwinder's price floor: below 1 - LLTV (8.5%).
    uint16 internal constant MAX_LOOPER_DISCOUNT = 800;

    // Morpho Blue USD3/USDC market.
    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant USD3_USDC_ORACLE = 0x68b4c2B2b2e245AB54a3bD55DfD5A9d84f029C06;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    bytes32 internal constant USD3_USDC_MARKET = 0xe3df58f9d3011b7481ff36b939fa5f8da642f34ea5792d25d3958dbf1efa26d7;

    uint64 internal constant ROUND = 1;
    /// @dev USD3's `ringFencedLiquidity` storage slot.
    uint256 internal constant RING_FENCED_LIQUIDITY_SLOT = 65;
    /// @dev How far the fence sits above USD3's drawable cash.
    uint256 internal constant FENCE_EXCESS = 5_000_000e6;

    address internal cashProbe = makeAddr("usd3-redemption-fork-cash-probe");

    function setUp() public override {
        super.setUp();
        if (!isForkTest) return;
        // Repayments wrap USDC through Aave, whose live Pool uses Cancun opcodes; the fork profile defaults to
        // Shanghai.
        IVmEvmVersion(address(vm)).setEvmVersion("cancun");

        _upgradeUsd3ToCurrent();
        vm.prank(ITokenizedStrategy(USD3_PROXY).keeper());
        ITokenizedStrategy(USD3_PROXY).report();
        _fenceAboveCash();

        address implementation = address(new USD3RedemptionAuction(USD3_PROXY, USDC));
        auction = USD3RedemptionAuction(
            address(
                new TransparentUpgradeableProxy(
                    implementation,
                    makeAddr("usd3-redemption-fork-proxy-owner"),
                    abi.encodeCall(USD3RedemptionAuction.initialize, (admin, ORIGINATION, poster))
                )
            )
        );
        unwinder = new USD3MorphoUnwinder(address(auction), MORPHO_BLUE, _marketParams(), MAX_LOOPER_DISCOUNT);
        vm.prank(admin);
        auction.setSource(address(unwinder), true);
        vm.prank(ITokenizedStrategy(USD3_PROXY).management());
        USD3(USD3_PROXY).setRingFenceBypass(address(auction), true);
    }

    function test_fork_marketIdMatchesLiveMarket() public requiresFork {
        assertEq(unwinder.marketId(), USD3_USDC_MARKET);
        assertEq(auction.owner(), admin);
        assertEq(auction.borrower(), ORIGINATION);
    }

    function test_fork_walletClaim() public requiresFork {
        // Fresh labels: forge's default "alice"/"bob" keys are public and carry EIP-7702 delegations on mainnet.
        address holder = makeAddr("usd3-redemption-fork-holder");
        deal(USD3_PROXY, holder, HOLDING, true);
        bytes32[] memory proof = _open(holder, address(0));
        vm.prank(holder);
        usd3.approve(address(auction), HOLDING);

        uint256 payout = auction.quote(HOLDING, DISCOUNT);
        uint256 repaid = vault.previewRedeem(HOLDING);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 debtBefore = _originationBorrowShares();
        uint256 cashBefore = usdc().balanceOf(address(auction));
        uint256 drawableBefore = _drawableCash();

        vm.prank(holder);
        auction.claim(ROUND, HOLDING, DISCOUNT, address(0), proof);

        _assertFencedCashUntouched(drawableBefore);

        assertEq(usdc().balanceOf(holder), payout, "paid NAV less discount");
        assertEq(usd3.balanceOf(holder), 0, "shares delivered");
        assertEq(usd3.totalSupply(), supplyBefore - HOLDING, "redeemed shares burned");
        assertLt(_originationBorrowShares(), debtBefore, "repayment applied to the origination debt");
        assertEq(
            cashBefore - usdc().balanceOf(address(auction)) + auction.accruedSpread(),
            repaid + auction.REPAY_MARGIN(),
            "auction spent the NAV plus the repay margin"
        );
        assertEq(auction.accruedSpread(), repaid - payout, "spread accrued");
        auction.sweepSpread();
        assertApproxEqAbs(vault.nav() - vault.totalAssets(), repaid - payout, 4, "spread swept to USD3");
    }

    function test_fork_looperClaim() public requiresFork {
        IMorphoBlueLooper morpho = IMorphoBlueLooper(MORPHO_BLUE);
        address looper = _openLoop();

        bytes32[] memory proof = _open(looper, address(unwinder));
        uint256 payout = auction.quote(HOLDING, DISCOUNT);
        uint256 repaid = vault.previewRedeem(HOLDING);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 cashBefore = usdc().balanceOf(address(auction));
        uint256 drawableBefore = _drawableCash();

        vm.prank(looper);
        auction.claim(ROUND, HOLDING, DISCOUNT, address(unwinder), proof);

        _assertFencedCashUntouched(drawableBefore);

        (, uint128 borrowShares, uint128 collateral) = morpho.position(USD3_USDC_MARKET, looper);
        assertEq(borrowShares, 0, "debt repaid");
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.totalSupply(), supplyBefore - HOLDING, "collateral redeemed and burned");
        assertApproxEqAbs(usdc().balanceOf(looper), payout, 2, "looper holds the full sale value");
        assertEq(
            cashBefore - usdc().balanceOf(address(auction)) + auction.accruedSpread(),
            repaid + auction.REPAY_MARGIN(),
            "fronted payout came back"
        );
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Opens a two-leaf round (`holder`'s HOLDING at DISCOUNT plus another winner's), funded by ops with the NAV
    /// plus payout headroom. Returns `holder`'s proof.
    function _open(address holder, address source) internal returns (bytes32[] memory proof) {
        bytes32 leaf = auction.leaf(ROUND, holder, HOLDING, DISCOUNT, source);
        bytes32 other = auction.leaf(ROUND, makeAddr("usd3-redemption-fork-other"), 1e6, 100, address(0));
        bytes32 root =
            leaf < other ? keccak256(abi.encodePacked(leaf, other)) : keccak256(abi.encodePacked(other, leaf));

        dealUSDC(
            address(auction), vault.previewRedeem(HOLDING) + auction.REPAY_MARGIN() + auction.quote(HOLDING, DISCOUNT)
        );
        vm.prank(poster);
        auction.openRound(ROUND, root, uint64(block.timestamp + 1 days));
        proof = new bytes32[](1);
        proof[0] = other;
    }

    /// @dev A looper with HOLDING USD3 posted on the live USD3/USDC market at 90% LTV against the 91.5% LLTV, who has
    /// authorized the unwinder. Adds lender liquidity first so the borrow fits whatever utilization the market is at.
    function _openLoop() internal returns (address looper) {
        IMorphoBlueLooper morpho = IMorphoBlueLooper(MORPHO_BLUE);
        IMorphoBlueMarket.MarketParams memory p = _marketParams();
        looper = makeAddr("usd3-redemption-fork-looper");

        address lender = makeAddr("usd3-redemption-fork-lender");
        dealUSDC(lender, 5_000_000e6);
        vm.startPrank(lender);
        usdc().approve(MORPHO_BLUE, type(uint256).max);
        morpho.supply(p, 5_000_000e6, 0, lender, "");
        vm.stopPrank();

        deal(USD3_PROXY, looper, HOLDING, true);
        uint256 borrowed = auction.quote(HOLDING, 0) * 90 / 100;
        vm.startPrank(looper);
        usd3.approve(MORPHO_BLUE, HOLDING);
        morpho.supplyCollateral(p, HOLDING, looper, "");
        morpho.borrow(p, borrowed, 0, looper, looper);
        morpho.setAuthorization(address(unwinder), true);
        vm.stopPrank();
    }

    /// @dev Models a stale fence, as on mainnet in December 2026 when a 9.8M fence stood against about 3.1M of drawable
    /// cash: the fence is written above all of USD3's drawable cash, so ordinary holders can withdraw nothing.
    function _fenceAboveCash() internal {
        vm.prank(ITokenizedStrategy(USD3_PROXY).management());
        USD3(USD3_PROXY).setRingFenceBypass(cashProbe, true);
        uint256 fence = _drawableCash() + FENCE_EXCESS;
        vm.store(USD3_PROXY, bytes32(RING_FENCED_LIQUIDITY_SLOT), bytes32(fence));
        assertEq(USD3(USD3_PROXY).ringFencedLiquidity(), fence, "fence slot");
        assertEq(vault.availableWithdrawLimit(address(1)), 0, "holders are fenced out");
    }

    /// @dev USD3's drawable cash for a bypassed owner: the fence is not subtracted, the floors are.
    function _drawableCash() internal view returns (uint256) {
        return vault.availableWithdrawLimit(cashProbe);
    }

    /// @dev A claim repays at least the cash it redeems, so the fenced cash is still there and holders stay fenced out.
    function _assertFencedCashUntouched(uint256 drawableBefore) internal view {
        assertGe(_drawableCash(), drawableBefore, "claim never spends fenced cash");
        assertLe(_drawableCash(), drawableBefore + auction.REPAY_MARGIN(), "claim leaves at most its repay margin");
        assertEq(vault.availableWithdrawLimit(address(1)), 0, "holders are still fenced out");
    }

    function _originationBorrowShares() internal view returns (uint256 shares) {
        (, shares,) =
            IMorphoCreditPosition(address(vault.morphoCredit())).position(Id.unwrap(vault.marketId()), ORIGINATION);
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
        address owner = ProxyAdmin(proxyAdmin).owner();
        vm.prank(owner);
        ProxyAdmin(proxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(USD3_PROXY), address(newImplementation), "");
    }
}
