// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "../../lib/openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {MarketParams} from "../interfaces/IMorpho.sol";
import {IHelper} from "../interfaces/IHelper.sol";

interface ICurveStableSwap {
    function exchange(int128 i, int128 j, uint256 dx, uint256 minDy) external returns (uint256);
}

interface IUSD3Redeem {
    function marketParams() external view returns (MarketParams memory);
    function redeem(uint256 shares, address receiver, address owner, uint256 maxLoss) external returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function availableWithdrawLimit(address owner) external view returns (uint256);
}

/// @title USD3CurveBuyback
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Holds USDC, buys USD3 below its share price on Curve (USDC -> crvUSD -> frxUSD -> USD3), repays exactly the
/// facility debt needed to open the USD3 withdraw capacity the redemption is missing, redeems the USD3 at its share
/// price, and keeps the USDC proceeds. The trade must return at least `usdcIn` plus the executor's `minProfit`; the
/// repay is spent on facility debt.
/// @dev UUPS proxy. The owner (the 24h parameters timelock) upgrades, sets the executor, transfers ownership and
/// withdraws funds. The executor (a hot wallet) can only trade. Redemption uses USD3's ordinary withdraw capacity, so a
/// trade reverts when that capacity is below the value of the USD3 bought. Storage is append-only across upgrades.
contract USD3CurveBuyback is Initializable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    IERC20 public constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 public constant CRVUSD = IERC20(0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E);
    IERC20 public constant FRXUSD = IERC20(0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29);
    IERC20 public constant USD3 = IERC20(0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc);

    IHelper public constant HELPER = IHelper(0x2A66F992bF227D2e50eF19EDD21503C3c4F3f682);
    address public constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    /// @notice Curve pool: coin 0 USDC, coin 1 crvUSD.
    ICurveStableSwap public constant USDC_CRVUSD_POOL = ICurveStableSwap(0x4DEcE678ceceb27446b35C672dC7d61F30bAD69E);
    /// @notice Curve pool: coin 0 frxUSD, coin 1 crvUSD.
    ICurveStableSwap public constant FRXUSD_CRVUSD_POOL = ICurveStableSwap(0x13e12BB0E6A2f1A3d6901a59a9d585e89A6243e1);
    /// @notice Curve pool: coin 0 frxUSD, coin 1 USD3.
    ICurveStableSwap public constant FRXUSD_USD3_POOL = ICurveStableSwap(0x7BA89Bc658c07569cfa6d7947adAA80181a24568);

    /// @dev Extra USDC repaid on top of the computed shortfall to absorb USDC <-> waUSDC <-> USD3 share rounding.
    uint256 internal constant REPAY_ROUNDING_BUFFER = 1_000;

    address public owner;
    address public executor;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ExecutorSet(address indexed previousExecutor, address indexed newExecutor);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event Bought(uint256 repaid, uint256 usdcIn, uint256 usd3Bought, uint256 usdcOut);

    error NotOwner();
    error NotExecutor();
    error ZeroAddress();
    error InsufficientProfit(uint256 usdcOut, uint256 minUsdcOut);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(address owner_, address executor_) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        executor = executor_;
        emit OwnershipTransferred(address(0), owner_);
        emit ExecutorSet(address(0), executor_);
    }

    /// @notice Swaps `usdcIn` of the contract's USDC to USD3 on Curve, repays the facility debt needed to open the
    /// withdraw capacity the redemption is missing, redeems all the USD3, and keeps the USDC. One transaction, so the
    /// capacity is used by this trade and is left at about zero. The contract must hold `usdcIn` plus the repay, which
    /// is at most the redemption value of the USD3 bought.
    /// @param usdcIn USDC to spend on the Curve buy.
    /// @param minProfit Minimum USDC gained over `usdcIn`; the trade reverts below it. This is the only slippage bound:
    /// the Curve hops take any output, and since the USD3 is redeemed at a share price that cannot change within the
    /// transaction, a floor on USDC out is a floor on the whole route.
    /// @return usdcOut USDC received from the redemption.
    function execute(uint256 usdcIn, uint256 minProfit) external returns (uint256 usdcOut) {
        if (msg.sender != executor) revert NotExecutor();

        USDC.forceApprove(address(USDC_CRVUSD_POOL), usdcIn);
        uint256 crvUsd = USDC_CRVUSD_POOL.exchange(0, 1, usdcIn, 0);

        CRVUSD.forceApprove(address(FRXUSD_CRVUSD_POOL), crvUsd);
        uint256 frxUsd = FRXUSD_CRVUSD_POOL.exchange(1, 0, crvUsd, 0);

        FRXUSD.forceApprove(address(FRXUSD_USD3_POOL), frxUsd);
        uint256 usd3 = FRXUSD_USD3_POOL.exchange(0, 1, frxUsd, 0);

        IUSD3Redeem vault = IUSD3Redeem(address(USD3));
        uint256 needed = vault.previewRedeem(usd3);
        uint256 room = vault.availableWithdrawLimit(address(this));
        uint256 repaid;
        if (needed > room) {
            repaid = needed - room + REPAY_ROUNDING_BUFFER;
            USDC.forceApprove(address(HELPER), repaid);
            HELPER.repay(vault.marketParams(), repaid, FACILITY_BORROWER, "");
        }

        usdcOut = vault.redeem(usd3, address(this), address(this), 0);
        if (usdcOut < usdcIn + minProfit) revert InsufficientProfit(usdcOut, usdcIn + minProfit);

        emit Bought(repaid, usdcIn, usd3, usdcOut);
    }

    function setExecutor(address newExecutor) external onlyOwner {
        emit ExecutorSet(executor, newExecutor);
        executor = newExecutor;
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function withdraw(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit Withdrawn(address(token), to, amount);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
