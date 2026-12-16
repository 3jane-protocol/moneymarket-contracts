// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.18;

import {MainnetForkBase} from "./MainnetForkBase.t.sol";
import {USD3} from "../../../../src/usd3/USD3.sol";
import {IUSD3} from "../../../../src/usd3/interfaces/IUSD3.sol";
import {Id} from "../../../../src/interfaces/IMorpho.sol";
import {AUTHORIZATION_TYPEHASH} from "../../../../src/libraries/ConstantsLib.sol";
import {USD3RedemptionAuction} from "../../../../src/usd3/USD3RedemptionAuction.sol";
import {IUSD3RedemptionAuction} from "../../../../src/usd3/interfaces/IUSD3RedemptionAuction.sol";
import {USD3MorphoLoopAdapter} from "../../../../src/usd3/USD3MorphoLoopAdapter.sol";
import {IMorphoBlueMarket} from "../../../../src/usd3/interfaces/IMorphoBlueMarket.sol";
import {IERC20} from "../../../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "../../../../lib/openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {ITokenizedStrategy} from "@tokenized-strategy/interfaces/ITokenizedStrategy.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "../../../../lib/openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "../../../../lib/openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "../../../../lib/openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/// @dev Morpho Blue entrypoints the fork test uses to open a looped position and sign an authorization.
interface IMorphoBlueLooper is IMorphoBlueMarket {
    function supply(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, bytes calldata data)
        external
        returns (uint256, uint256);
    function supplyCollateral(MarketParams calldata p, uint256 assets, address onBehalf, bytes calldata data) external;
    function borrow(MarketParams calldata p, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256);
    function nonce(address authorizer) external view returns (uint256);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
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
 * @notice Funds the auction reserve, opens a round and claims allocations through the auction proxy against the live
 * USD3 proxy (upgraded to the current implementation) and its own permit, MorphoCredit, the production Helper and the
 * origination account's real debt, plus a looper on the live Morpho Blue USD3/USDC market authorizing the adapter by
 * signature and paid through a Morpho Blue flash loan.
 */
contract USD3RedemptionAuctionForkTest is MainnetForkBase {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    IUSD3RedemptionAuction internal auction;
    USD3MorphoLoopAdapter internal adapter;
    IERC20 internal usd3 = IERC20(USD3_PROXY);
    IUSD3 internal vault = IUSD3(USD3_PROXY);

    address internal admin = makeAddr("admin");
    address internal settler = makeAddr("settler");
    // The protocol origination account: the borrower whose debt `fundReserve` repays.
    address internal constant ORIGINATION = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;
    uint256 internal constant HOLDING = 1_000_000e6;

    // Morpho Blue USD3/USDC market.
    address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant USD3_USDC_ORACLE = 0x68b4c2B2b2e245AB54a3bD55DfD5A9d84f029C06;
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    bytes32 internal constant USD3_USDC_MARKET = 0xe3df58f9d3011b7481ff36b939fa5f8da642f34ea5792d25d3958dbf1efa26d7;

    uint64 internal round;

    function setUp() public override {
        super.setUp();
        if (!isForkTest) return;
        // Repayments wrap USDC through Aave, whose live Pool uses Cancun opcodes; the fork profile defaults to
        // Shanghai.
        IVmEvmVersion(address(vm)).setEvmVersion("cancun");

        _upgradeUsd3ToCurrent();
        vm.prank(ITokenizedStrategy(USD3_PROXY).keeper());
        ITokenizedStrategy(USD3_PROXY).report();
        // Claims only reach cash beyond the LCC ring fence. Model the state after management has released it for
        // settled purchases, so the reserve is withdrawable.
        uint256 fence = USD3(USD3_PROXY).ringFencedLiquidity();
        if (fence > 0) {
            vm.prank(ITokenizedStrategy(USD3_PROXY).management());
            USD3(USD3_PROXY).releaseRingFence(fence);
        }

        USD3RedemptionAuction implementation = new USD3RedemptionAuction(USD3_PROXY, USDC, MORPHO_BLUE);
        bytes memory init =
            abi.encodeCall(USD3RedemptionAuction.initialize, (admin, settler, ORIGINATION, 1_000, 1 days));
        auction = IUSD3RedemptionAuction(address(new TransparentUpgradeableProxy(address(implementation), admin, init)));
        vm.prank(ITokenizedStrategy(USD3_PROXY).management());
        USD3(USD3_PROXY).setRedemptionAuction(address(auction));

        dealUSDC(settler, 10_000_000e6);
        vm.prank(settler);
        usdc().approve(address(auction), type(uint256).max);

        adapter = new USD3MorphoLoopAdapter(MORPHO_BLUE, address(auction), _marketParams(), 825);
        vm.prank(admin);
        auction.setSource(address(adapter), true);
        round = uint64(block.timestamp);
    }

    function test_fork_marketParamsMatchLiveMarket() public requiresFork {
        assertEq(adapter.marketId(), USD3_USDC_MARKET);
    }

    function test_fork_walletClaimUnderUsd3Permit() public requiresFork {
        // Fresh labels: forge's default "alice"/"bob" keys are public and carry EIP-7702 delegations on mainnet.
        (address alice, uint256 aliceKey) = makeAddrAndKey("usd3-redemption-fork-alice");
        deal(USD3_PROXY, alice, HOLDING, true);

        uint256 debtBefore = _originationBorrowShares();
        IUSD3RedemptionAuction.Claim memory c = _openWith(alice, aliceKey, address(0));
        assertLt(_originationBorrowShares(), debtBefore, "funding repaid the origination debt");

        uint256 payout = auction.quote(HOLDING, 200);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 reserveBefore = auction.reserve();
        uint256 ppsBefore = vault.convertToAssets(1e6);

        bytes memory permit = _signPermit(aliceKey, alice, HOLDING);
        vm.prank(alice);
        auction.claim(c, permit);

        assertEq(usdc().balanceOf(alice), payout, "alice paid NAV less her discount");
        assertEq(usd3.balanceOf(alice), 0, "alice delivered under her permit");
        assertEq(usd3.totalSupply(), supplyBefore - HOLDING, "every share sold is burned");
        assertEq(auction.reserve(), reserveBefore - payout, "reserve drawn by the payout");
        assertGt(vault.convertToAssets(1e6), ppsBefore, "the discount raises the price per share");
        assertEq(usdc().balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
    }

    function test_fork_looperSignsMorphoAuthorization() public requiresFork {
        IMorphoBlueLooper morpho = IMorphoBlueLooper(MORPHO_BLUE);
        IMorphoBlueMarket.MarketParams memory p = _marketParams();
        (address looper, uint256 looperKey) = makeAddrAndKey("usd3-redemption-fork-looper");

        // Lender liquidity so the borrow below fits whatever utilization the market is at.
        address lender = makeAddr("usd3-redemption-fork-lender");
        dealUSDC(lender, 5_000_000e6);
        vm.startPrank(lender);
        usdc().approve(MORPHO_BLUE, type(uint256).max);
        morpho.supply(p, 5_000_000e6, 0, lender, "");
        vm.stopPrank();

        // Looper at 90% LTV against the 91.5% LLTV.
        deal(USD3_PROXY, looper, HOLDING, true);
        vm.startPrank(looper);
        usd3.approve(MORPHO_BLUE, HOLDING);
        morpho.supplyCollateral(p, HOLDING, looper, "");
        morpho.borrow(p, auction.quote(HOLDING, 0) * 90 / 100, 0, looper, looper);
        vm.stopPrank();

        IUSD3RedemptionAuction.Claim memory c = _openWith(looper, looperKey, address(adapter));
        bytes memory auth = _signMorphoAuth(morpho, looperKey, looper);
        uint256 proceeds = auction.quote(HOLDING, 200);
        uint256 supplyBefore = usd3.totalSupply();
        uint256 reserveBefore = auction.reserve();

        // The adapter needs the payout before it can release the collateral; the auction flash-borrows it from the
        // live Morpho Blue singleton and repays it from the withdrawal.
        vm.prank(looper);
        auction.claim(c, auth);

        (, uint128 borrowShares, uint128 collateral) = morpho.position(USD3_USDC_MARKET, looper);
        assertEq(borrowShares, 0, "debt repaid");
        assertEq(collateral, 0, "collateral withdrawn");
        assertEq(usd3.totalSupply(), supplyBefore - HOLDING, "all collateral burned");
        assertApproxEqAbs(usdc().balanceOf(looper), proceeds, 2, "looper holds the full sale value");
        assertEq(auction.reserve(), reserveBefore - proceeds, "reserve drawn by the payout");
        assertEq(usdc().balanceOf(address(auction)), 0, "auction holds no USDC");
        assertEq(usd3.balanceOf(address(auction)), 0, "auction holds no USD3");
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev `owner` signs a bid for HOLDING at 2%; the settler funds the reserve with its NAV (repaying the origination
    /// debt) and opens the round with a two-leaf book (that bid fully allocated plus another winner's). Returns the
    /// claim `owner` submits.
    function _openWith(address owner, uint256 key, address source)
        internal
        returns (IUSD3RedemptionAuction.Claim memory c)
    {
        c.bid = IUSD3RedemptionAuction.Bid({shares: HOLDING, discountBps: 200, round: round, source: source});
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(key, auction.hashBid(owner, c.bid));
        c.signature = abi.encodePacked(r, s_, v);
        c.allocated = HOLDING;

        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(round, owner, HOLDING, uint16(200), source))));
        bytes32 other = keccak256(
            bytes.concat(keccak256(abi.encode(round, makeAddr("otherWinner"), uint256(1e6), uint16(100), address(0))))
        );
        bytes32 root =
            leaf < other ? keccak256(abi.encodePacked(leaf, other)) : keccak256(abi.encodePacked(other, leaf));
        uint256 reserve = auction.quote(HOLDING, 0);

        vm.startPrank(settler);
        auction.fundReserve(reserve);
        auction.openRound(round, root);
        vm.stopPrank();
        c.proof = new bytes32[](1);
        c.proof[0] = other;
    }

    function _signPermit(uint256 key, address owner, uint256 value) internal view returns (bytes memory) {
        uint256 deadline = block.timestamp + 7 days;
        IERC20Permit permit = IERC20Permit(USD3_PROXY);
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_TYPEHASH, owner, address(auction), value, permit.nonces(owner), deadline));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", permit.DOMAIN_SEPARATOR(), structHash)));
        return abi.encode(deadline, v, r, s);
    }

    function _signMorphoAuth(IMorphoBlueLooper morpho, uint256 key, address looper)
        internal
        view
        returns (bytes memory)
    {
        IMorphoBlueMarket.Authorization memory a = IMorphoBlueMarket.Authorization({
            authorizer: looper,
            authorized: address(adapter),
            isAuthorized: true,
            nonce: morpho.nonce(looper),
            deadline: block.timestamp + 7 days
        });
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", morpho.DOMAIN_SEPARATOR(), keccak256(abi.encode(AUTHORIZATION_TYPEHASH, a)))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(a, IMorphoBlueMarket.Signature({v: v, r: r, s: s}));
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
