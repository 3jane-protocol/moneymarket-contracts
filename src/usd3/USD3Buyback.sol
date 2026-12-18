// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {IERC20} from "../../lib/openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../../lib/openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "../../lib/openzeppelin/contracts/utils/Address.sol";
import {Initializable} from "../../lib/openzeppelin/contracts/proxy/utils/Initializable.sol";
import {MarketParams} from "../interfaces/IMorpho.sol";
import {IHelper} from "../interfaces/IHelper.sol";

interface IUSD3Redeem {
    function marketParams() external view returns (MarketParams memory);
    function redeem(uint256 shares, address receiver, address owner, uint256 maxLoss) external returns (uint256);
    function previewRedeem(uint256 shares) external view returns (uint256);
    function availableWithdrawLimit(address owner) external view returns (uint256);
}

/// @title USD3Buyback
/// @author 3Jane
/// @custom:contact support@3jane.xyz
/// @notice Holds USDC, buys USD3 below its share price through executor-supplied calls to owner-allowlisted targets,
/// repays exactly the facility debt needed to open the USD3 withdraw capacity the redemption is missing, redeems the
/// USD3 at its share price, and keeps the USDC proceeds. The trade must return at least the USDC it spent plus
/// `minProfit`, whatever the calls do; the repay is spent on facility debt.
/// @dev Deployed behind a TransparentUpgradeableProxy whose ProxyAdmin is owned by the 7d upgrade timelock. The owner
/// (the 24h parameters timelock) allowlists call targets, sets the executor, transfers ownership and withdraws funds.
/// The executor (a hot wallet) can only trade. Token approvals are made by the contract per call and reset to zero
/// after it, and USDC, USD3, the Helper and this contract can never be targets, so no approval outlives a call. The
/// owner must only allowlist targets that keep no balances or approvals for their callers (swap pools, mint contracts,
/// aggregator routers), never tokens, Permit2, or vaults this contract holds shares in: within one call the profit
/// check bounds the result, but state such a target keeps for this contract would outlive the call. Storage is
/// append-only
/// across upgrades.
contract USD3Buyback is Initializable {
    using SafeERC20 for IERC20;

    IERC20 public constant USDC = IERC20(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
    IERC20 public constant USD3 = IERC20(0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc);
    IHelper public constant HELPER = IHelper(0x2A66F992bF227D2e50eF19EDD21503C3c4F3f682);
    address public constant FACILITY_BORROWER = 0x3Ff3ff33D20a086834A095ed6ed562c9e189291b;

    /// @dev Extra USDC repaid on top of the computed shortfall to absorb USDC <-> waUSDC <-> USD3 share rounding.
    uint256 internal constant REPAY_ROUNDING_BUFFER = 1_000;

    /// @notice One step of the buy route. `approveToken` is approved to `target` for `approveAmount` before the call
    /// and reset to zero after it; set `approveAmount` to 0 for no approval.
    struct Call {
        address target;
        IERC20 approveToken;
        uint256 approveAmount;
        bytes data;
    }

    address public owner;
    address public executor;
    mapping(address => bool) public allowedTarget;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ExecutorSet(address indexed previousExecutor, address indexed newExecutor);
    event AllowedTargetSet(address indexed target, bool allowed);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event Bought(uint256 usdcSpent, uint256 usd3Bought, uint256 repaid, uint256 usdcOut);

    error NotOwner();
    error NotExecutor();
    error ZeroAddress();
    error InvalidTarget(address target);
    error TargetNotAllowed(address target);
    error ExceedsMaxUsdcIn(uint256 spent, uint256 maxUsdcIn);
    error InsufficientProfit(uint256 usdcOut, uint256 minUsdcOut);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function initialize(address owner_, address executor_, address[] calldata targets) external initializer {
        if (owner_ == address(0)) revert ZeroAddress();
        owner = owner_;
        executor = executor_;
        emit OwnershipTransferred(address(0), owner_);
        emit ExecutorSet(address(0), executor_);
        for (uint256 i; i < targets.length; ++i) {
            _setAllowedTarget(targets[i], true);
        }
    }

    /// @notice Runs `calls` to turn USDC into USD3, repays the facility debt needed to open the withdraw capacity the
    /// redemption is missing, redeems all the USD3 bought, and keeps the USDC. One transaction, so the capacity is used
    /// by this trade and left at about zero. The contract must hold the USDC the calls spend plus the repay, which is
    /// at most the redemption value of the USD3 bought.
    /// @param calls Buy route, e.g. a Frax frxUSD mint then a Curve frxUSD -> USD3 swap. Targets must be allowlisted.
    /// @param maxUsdcIn Most USDC the calls may spend.
    /// @param minProfit Minimum USDC gained over the USDC spent; the trade reverts below it. This is the only slippage
    /// bound: the USD3 is redeemed at a share price that cannot change within the transaction.
    /// @return usdcOut USDC received from the redemption.
    function execute(Call[] calldata calls, uint256 maxUsdcIn, uint256 minProfit) external returns (uint256 usdcOut) {
        if (msg.sender != executor) revert NotExecutor();

        uint256 usdcBefore = USDC.balanceOf(address(this));
        uint256 usd3Before = USD3.balanceOf(address(this));

        for (uint256 i; i < calls.length; ++i) {
            Call calldata c = calls[i];
            if (!allowedTarget[c.target]) revert TargetNotAllowed(c.target);
            if (c.approveAmount > 0) c.approveToken.forceApprove(c.target, c.approveAmount);
            Address.functionCall(c.target, c.data);
            if (c.approveAmount > 0) c.approveToken.forceApprove(c.target, 0);
        }

        uint256 usdcAfter = USDC.balanceOf(address(this));
        uint256 spent = usdcBefore > usdcAfter ? usdcBefore - usdcAfter : 0;
        if (spent > maxUsdcIn) revert ExceedsMaxUsdcIn(spent, maxUsdcIn);
        uint256 usd3 = USD3.balanceOf(address(this)) - usd3Before;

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
        if (usdcOut < spent + minProfit) revert InsufficientProfit(usdcOut, spent + minProfit);

        emit Bought(spent, usd3, repaid, usdcOut);
    }

    function setAllowedTarget(address target, bool allowed) external onlyOwner {
        _setAllowedTarget(target, allowed);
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

    function _setAllowedTarget(address target, bool allowed) private {
        if (
            target == address(0) || target == address(USDC) || target == address(USD3) || target == address(HELPER)
                || target == address(this)
        ) revert InvalidTarget(target);
        allowedTarget[target] = allowed;
        emit AllowedTargetSet(target, allowed);
    }
}
