// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {IRingFenceBypassUSD3, RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

/**
 * @title VerifyRingFenceBypass
 * @notice Read-only checks while the bundles from 02_GenerateSafeBundles are in flight.
 * @dev FOUNDRY_PROFILE=script forge script script/deploy/upgrade/ring-fence-bypass/03_VerifyRingFenceBypass.s.sol \
 *        --rpc-url mainnet                     (operation status)
 *      ... --sig "verify()"                     (after both execute: upgrade landed, both proxies listed)
 */
contract VerifyRingFenceBypass is Script, RingFenceBypassUpgradeBase {
    function run() external view {
        console2.log("USD3 implementation:", _usd3Impl());
        console2.log("--- Upgrade (7d timelock)");
        logOperationState(UPGRADE_TIMELOCK_7D, _upgradeOperationId());
        console2.log("--- Listing (24h timelock)");
        logOperationState(TIMELOCK_24H, _listingOperationId());
    }

    function verify() external view {
        require(_upgraded(), "USD3 implementation slot does not match");
        IRingFenceBypassUSD3 usd3 = IRingFenceBypassUSD3(USD3_PROXY);
        require(usd3.ringFenceBypass(AUCTION_PROXY), "auction not listed");
        require(usd3.ringFenceBypass(AUCTION_V2_PROXY), "auction v2 not listed");
        require(usd3.ringFenceBypass(BUYBACK_PROXY), "buyback not listed");
        console2.log("PASS: USD3 runs", _usd3Impl());
        console2.log("PASS: V1 auction, V2 auction and buyback are on the ring-fence bypass list");
    }
}
