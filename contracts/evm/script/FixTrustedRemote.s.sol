// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {PTBridge} from "src/PTBridge.sol";

/**
 * @title FixTrustedRemoteScript
 * @notice Re-points the bridge's trusted remote to the correct Stellar
 *         messenger strkey. Use this when a prior deploy wrote a placeholder
 *         (e.g. "C..." pasted from the docs) into trustedRemote.
 *
 * Env vars (all required):
 *   - EVM_BRIDGE_ADDRESS          the deployed PTBridge proxy on this chain
 *   - EVM_MESSENGER_ADDRESS       the deployed AxelarMessenger proxy on this chain
 *   - STELLAR_MAINNET_MESSENGER   the correct 56-char Stellar messenger strkey
 *   - PRIVATE_KEY  OR  EVM_DEPLOYER_ADDRESS + --account
 *
 * Usage:
 *   set -a; source ../../.env; set +a
 *   forge script script/FixTrustedRemote.s.sol:FixTrustedRemoteScript \
 *     --rpc-url "$ETHEREUM_RPC_URL" \
 *     --account "$EVM_KEYSTORE" \
 *     --broadcast --slow
 */
contract FixTrustedRemoteScript is Script {
    function _isValidStrkey(string memory s) internal pure returns (bool) {
        bytes memory b = bytes(s);
        if (b.length != 56) return false;
        if (b[0] != bytes1("C")) return false;
        for (uint256 i = 1; i < 56; i++) {
            bytes1 c = b[i];
            bool isUpper = c >= bytes1("A") && c <= bytes1("Z");
            bool isBase32Digit = c >= bytes1("2") && c <= bytes1("7");
            if (!isUpper && !isBase32Digit) return false;
        }
        return true;
    }

    function _resolveDeployer() internal view returns (address) {
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            return vm.addr(pk);
        } catch {}
        return vm.envAddress("EVM_DEPLOYER_ADDRESS");
    }

    function run() public {
        address bridgeAddr = vm.envAddress("EVM_BRIDGE_ADDRESS");
        address messengerAddr = vm.envAddress("EVM_MESSENGER_ADDRESS");
        string memory stellarMessenger = vm.envString("STELLAR_MAINNET_MESSENGER");

        require(
            _isValidStrkey(stellarMessenger),
            "STELLAR_MAINNET_MESSENGER must be a 56-char C... strkey"
        );

        PTBridge bridge = PTBridge(bridgeAddr);
        string memory before_ = bridge.trustedRemote();
        console2.log("=== FixTrustedRemote ===");
        console2.log("Chain ID:        ", block.chainid);
        console2.log("Bridge:          ", bridgeAddr);
        console2.log("Messenger:       ", messengerAddr);
        console2.log("trustedRemote NOW:", before_);
        console2.log("trustedRemote NEW:", stellarMessenger);
        console2.log("");

        address deployer = _resolveDeployer();
        console2.log("Deployer:", deployer);

        // migrateMessenger sets BOTH the messenger and trustedRemote
        // atomically. We pass the existing messenger so only the remote
        // changes; the function rejects address(0).
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            vm.startBroadcast(pk);
        } catch {
            vm.startBroadcast(deployer);
        }

        bridge.migrateMessenger(messengerAddr, stellarMessenger);

        vm.stopBroadcast();

        string memory after_ = bridge.trustedRemote();
        console2.log("");
        console2.log("trustedRemote NOW:", after_);
        require(
            keccak256(bytes(after_)) == keccak256(bytes(stellarMessenger)),
            "trustedRemote did not update"
        );
        console2.log("Trusted remote fixed.");
    }
}
