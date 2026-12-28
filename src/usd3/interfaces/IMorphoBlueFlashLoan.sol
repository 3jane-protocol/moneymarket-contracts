// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.8.22 <0.9.0;

/// @title IMorphoBlueFlashLoan
/// @notice Canonical Morpho Blue's fee-free flash loan. Morpho Blue sends `assets` of `token` to the caller, calls
/// `onMorphoFlashLoan` on the caller, then pulls `assets` back from it.
interface IMorphoBlueFlashLoan {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

/// @title IMorphoBlueFlashLoanCallback
/// @notice Callback Morpho Blue invokes on the `flashLoan` caller after sending the loaned assets and before pulling
/// them back.
interface IMorphoBlueFlashLoanCallback {
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
}
