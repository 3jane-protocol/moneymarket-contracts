// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.22;

import {Script, console2} from "forge-std/Script.sol";
import {IRingFenceBypassUSD3, RingFenceBypassUpgradeBase} from "./RingFenceBypassUpgradeBase.s.sol";

interface ISafeNonce {
    function nonce() external view returns (uint256);
}

/**
 * @title GenerateSafeBundles
 * @notice Writes the Main Safe transactions for the ring-fence bypass still to do as Safe Transaction Builder files,
 *         then simulates them in order on a fork as the Safe:
 *
 *           ethereum-nonce-<n>-schedule-usd3-upgrade-7d.json          now (skipped once the upgrade is scheduled)
 *           ethereum-nonce-<n>-schedule-ring-fence-bypass-24h.json    now
 *           ethereum-nonce-<n>-execute-usd3-upgrade-7d.json           once the 7 days have passed
 *           ethereum-nonce-<n>-execute-ring-fence-bypass-24h.json     after the upgrade
 *
 *         Files go to output/ring-fence-bypass/, numbered from the Safe's current nonce: the nonce each bundle
 *         executes at if nothing else lands first. The
 *         listing cannot execute before the upgrade, since `setRingFenceBypass` does not exist until then; the
 *         simulation checks that too. No key is needed: Safe owners import the files in the Transaction Builder.
 * @dev Usage (after 01_DeployUSD3Implementation):
 *      FOUNDRY_PROFILE=script forge script script/deploy/upgrade/ring-fence-bypass/02_GenerateSafeBundles.s.sol \
 *        --rpc-url mainnet
 */
contract GenerateSafeBundles is Script, RingFenceBypassUpgradeBase {
    string internal constant DIR = "./output/ring-fence-bypass";

    function run() external {
        _requireUpgradeTopology();
        _requireListingTopology();
        address impl = _requireImplDeployed();
        require(!_upgraded(), "USD3 already upgraded");
        bytes32 upgradeId = _upgradeOperationId();
        bytes32 listingId = _listingOperationId();
        require(!isOperation(TIMELOCK_24H, listingId), "listing already scheduled");
        bool upgradeScheduled = isOperation(UPGRADE_TIMELOCK_7D, upgradeId);

        (bytes memory scheduleUpgrade, bytes memory executeUpgrade) = _upgradeCalls();
        (bytes memory scheduleListing, bytes memory executeListing) = _listingCalls();

        uint256 n = ISafeNonce(SAFE_ADDRESS).nonce();
        vm.createDir(DIR, true);
        if (!upgradeScheduled) _write(n++, "schedule-usd3-upgrade-7d", UPGRADE_TIMELOCK_7D, scheduleUpgrade);
        _write(n++, "schedule-ring-fence-bypass-24h", TIMELOCK_24H, scheduleListing);
        _write(n++, "execute-usd3-upgrade-7d", UPGRADE_TIMELOCK_7D, executeUpgrade);
        _write(n, "execute-ring-fence-bypass-24h", TIMELOCK_24H, executeListing);

        console2.log("USD3 implementation:", impl);
        console2.log("Upgrade operation id:", vm.toString(upgradeId));
        console2.log("Listing operation id:", vm.toString(listingId));
        if (upgradeScheduled) {
            console2.log("Upgrade already scheduled, ready at:", getOperationTimestamp(UPGRADE_TIMELOCK_7D, upgradeId));
        }

        _simulate(upgradeScheduled, scheduleUpgrade, scheduleListing, executeUpgrade, executeListing);
        console2.log("PASS: schedule -> listing blocked until upgrade -> upgrade -> listing");
    }

    function _upgradeCalls() private pure returns (bytes memory schedule, bytes memory execute) {
        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _upgradeOperation();
        schedule = encodeScheduleBatch(targets, values, datas, predecessor, salt, SEVEN_DAY_DELAY);
        execute = encodeExecuteBatch(targets, values, datas, predecessor, salt);
    }

    function _listingCalls() private pure returns (bytes memory schedule, bytes memory execute) {
        (address[] memory targets, uint256[] memory values, bytes[] memory datas, bytes32 salt, bytes32 predecessor) =
            _listingOperation();
        schedule = encodeScheduleBatch(targets, values, datas, predecessor, salt, ONE_DAY_DELAY);
        execute = encodeExecuteBatch(targets, values, datas, predecessor, salt);
    }

    function _write(uint256 nonce, string memory action, address to, bytes memory data) private {
        string memory path = string.concat(DIR, "/ethereum-nonce-", vm.toString(nonce), "-", action, ".json");
        string memory json = string.concat(
            '{"chainId":"1","safeAddress":"',
            vm.toString(SAFE_ADDRESS),
            '","meta":{"txBuilderVersion":"1.16.5"},"transactions":[{"to":"',
            vm.toString(to),
            '","value":"0","data":"',
            vm.toString(data),
            '"}]}'
        );
        vm.writeJson(json, path);
        console2.log("Wrote", path);
    }

    function _simulate(
        bool upgradeScheduled,
        bytes memory scheduleUpgrade,
        bytes memory scheduleListing,
        bytes memory executeUpgrade,
        bytes memory executeListing
    ) private {
        if (!upgradeScheduled) _asSafe(UPGRADE_TIMELOCK_7D, scheduleUpgrade);
        _asSafe(TIMELOCK_24H, scheduleListing);
        uint256 upgradeReady = getOperationTimestamp(UPGRADE_TIMELOCK_7D, _upgradeOperationId());
        uint256 listingReady = getOperationTimestamp(TIMELOCK_24H, _listingOperationId());

        if (listingReady < upgradeReady) {
            vm.warp(listingReady);
            vm.prank(SAFE_ADDRESS);
            (bool early,) = TIMELOCK_24H.call(executeListing);
            require(!early, "SIM FAILED: listing executed before the upgrade");
        }

        vm.warp(upgradeReady > listingReady ? upgradeReady : listingReady);
        _asSafe(UPGRADE_TIMELOCK_7D, executeUpgrade);
        require(_upgraded(), "SIM FAILED: USD3 not upgraded");
        _asSafe(TIMELOCK_24H, executeListing);

        IRingFenceBypassUSD3 usd3 = IRingFenceBypassUSD3(USD3_PROXY);
        require(
            usd3.ringFenceBypass(AUCTION_PROXY) && usd3.ringFenceBypass(AUCTION_V2_PROXY)
                && usd3.ringFenceBypass(BUYBACK_PROXY),
            "SIM FAILED: not listed"
        );
    }

    function _asSafe(address to, bytes memory data) private {
        vm.prank(SAFE_ADDRESS);
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}
