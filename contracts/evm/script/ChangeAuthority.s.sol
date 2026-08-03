// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {AccessManagedUpgradeable} from "@openzeppelin/contracts-upgradeable/access/manager/AccessManagedUpgradeable.sol";

/**
 * @title ChangeAuthorityScript
 * @notice Repoints AccessManaged contracts (bridge + messenger) at a different
 *         AccessManager. Use when a deploy ran without EVM_ACCESS_MANAGER and
 *         the new contracts ended up on a fresh AccessManager that you don't
 *         want.
 *
 *         Per OZ AccessManagedUpgradeable, `setAuthority` is callable only by
 *         the contract's CURRENT authority (the AccessManager itself). The
 *         deployer (admin of the current AccessManager) calls
 *         `currentAM.execute(target, abi.encodeCall(setAuthority, targetAM))`
 *         to make the AM perform the switch.
 *
 * Env vars (all required):
 *   - EVM_ACCESS_MANAGER          target AccessManager (where the contracts should point)
 *   - EVM_BRIDGE_ADDRESS          PTBridge proxy
 *   - EVM_MESSENGER_ADDRESS       AxelarMessenger proxy
 *   - PRIVATE_KEY  OR  EVM_DEPLOYER_ADDRESS + --account
 *
 * The current authority is read from each target contract — no need to set it
 * yourself. The deployer must be ADMIN of the *current* AccessManager (which
 * is true if you ran the most recent deploy with your wallet).
 *
 * Usage:
 *   set -a; source ../../.env; set +a
 *   export EVM_ACCESS_MANAGER=0x<old_access_manager_or_target>
 *   export EVM_BRIDGE_ADDRESS=0x...
 *   export EVM_MESSENGER_ADDRESS=0x...
 *   forge script script/ChangeAuthority.s.sol:ChangeAuthorityScript \
 *     --rpc-url "$ETHEREUM_RPC_URL" \
 *     --account "$EVM_KEYSTORE" \
 *     --broadcast --slow
 */
contract ChangeAuthorityScript is Script {
    function _resolveDeployer() internal view returns (address) {
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            return vm.addr(pk);
        } catch {}
        return vm.envAddress("EVM_DEPLOYER_ADDRESS");
    }

    function run() public {
        address targetAM = vm.envAddress("EVM_ACCESS_MANAGER");
        address bridge = vm.envAddress("EVM_BRIDGE_ADDRESS");
        address messenger = vm.envAddress("EVM_MESSENGER_ADDRESS");

        require(targetAM.code.length > 0, "EVM_ACCESS_MANAGER has no code");
        require(bridge.code.length > 0, "EVM_BRIDGE_ADDRESS has no code");
        require(messenger.code.length > 0, "EVM_MESSENGER_ADDRESS has no code");

        address bridgeAuth = AccessManagedUpgradeable(bridge).authority();
        address messengerAuth = AccessManagedUpgradeable(messenger).authority();

        console2.log("=== ChangeAuthority ===");
        console2.log("Chain ID:                ", block.chainid);
        console2.log("Bridge:                  ", bridge);
        console2.log("  current authority:     ", bridgeAuth);
        console2.log("Messenger:               ", messenger);
        console2.log("  current authority:     ", messengerAuth);
        console2.log("Target AccessManager:    ", targetAM);
        console2.log("");

        if (bridgeAuth == targetAM && messengerAuth == targetAM) {
            console2.log("Already pointed at target AccessManager. No-op.");
            return;
        }

        address deployer = _resolveDeployer();
        console2.log("Deployer:", deployer);

        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            vm.startBroadcast(pk);
        } catch {
            vm.startBroadcast(deployer);
        }

        if (bridgeAuth != targetAM) {
            console2.log("Migrating bridge authority -> target");
            AccessManager(bridgeAuth).execute(
                bridge,
                abi.encodeCall(AccessManagedUpgradeable.setAuthority, (targetAM))
            );
        }

        if (messengerAuth != targetAM) {
            console2.log("Migrating messenger authority -> target");
            AccessManager(messengerAuth).execute(
                messenger,
                abi.encodeCall(AccessManagedUpgradeable.setAuthority, (targetAM))
            );
        }

        vm.stopBroadcast();

        require(
            AccessManagedUpgradeable(bridge).authority() == targetAM,
            "bridge authority did not switch"
        );
        require(
            AccessManagedUpgradeable(messenger).authority() == targetAM,
            "messenger authority did not switch"
        );

        console2.log("");
        console2.log("Authorities migrated successfully.");
    }
}
