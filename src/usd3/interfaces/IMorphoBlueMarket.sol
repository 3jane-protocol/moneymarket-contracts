// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IMorphoBlueMarket
/// @notice The canonical Morpho Blue singleton entrypoints used to unwind USD3-collateral positions and to flash-borrow
/// a looper's payout during a redemption-auction claim.
/// @dev Canonical Morpho Blue ABI, not the MorphoCredit fork in `src/interfaces/IMorpho.sol`, whose market parameters
/// carry an extra `creditLine` field. `src/lcc/interfaces/IMorphoBlue.sol` declares the same ABI but is pinned to the
/// LCC module's compiler and EVM settings.
interface IMorphoBlueMarket {
    struct MarketParams {
        address loanToken;
        address collateralToken;
        address oracle;
        address irm;
        uint256 lltv;
    }

    struct Authorization {
        address authorizer;
        address authorized;
        bool isAuthorized;
        uint256 nonce;
        uint256 deadline;
    }

    struct Signature {
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    function repay(
        MarketParams calldata marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes calldata data
    ) external returns (uint256 assetsRepaid, uint256 sharesRepaid);

    function withdrawCollateral(MarketParams calldata marketParams, uint256 assets, address onBehalf, address receiver)
        external;

    function accrueInterest(MarketParams calldata marketParams) external;

    /// @notice Lends `assets` of `token` to the caller, calls `onMorphoFlashLoan(assets, data)` on it, then pulls
    /// `assets` back. Fee-free.
    function flashLoan(address token, uint256 assets, bytes calldata data) external;

    function setAuthorizationWithSig(Authorization calldata authorization, Signature calldata signature) external;

    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);

    function market(bytes32 id)
        external
        view
        returns (
            uint128 totalSupplyAssets,
            uint128 totalSupplyShares,
            uint128 totalBorrowAssets,
            uint128 totalBorrowShares,
            uint128 lastUpdate,
            uint128 fee
        );
}
