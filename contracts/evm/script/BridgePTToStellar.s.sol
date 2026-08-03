// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PTBridge} from "src/PTBridge.sol";

/**
 * @title BridgePTToStellarScript
 * @notice One-shot bridge from an EVM chain to Stellar.
 *
 * Required env vars:
 *   - EVM_BRIDGE_ADDRESS    deployed PTBridge proxy on this chain
 *   - PT_ADDRESS            ERC20 PT contract to bridge (must be supported)
 *   - AMOUNT                amount in token base units (e.g. 1e18 for 1 token)
 *   - STELLAR_RECIPIENT     56-char G... Stellar account address
 *
 * Optional:
 *   - REFUND_ADDRESS        for unused Axelar gas refund (defaults to deployer)
 *   - MIN_AMOUNT_OUT        slippage floor (default 0 = no minimum)
 *   - GAS_VALUE             msg.value override in wei
 *                           (default: estimateBridgeCost() * 1.2)
 *
 * Signing:
 *   - PRIVATE_KEY  OR  EVM_DEPLOYER_ADDRESS + --account
 *
 * Usage:
 *   set -a; source ../../.env; set +a
 *   export EVM_BRIDGE_ADDRESS=0x7e7401a74c7d3aba87c9a3797162d96503255add
 *   export PT_ADDRESS=0x...
 *   export AMOUNT=1000000000000000000
 *   export STELLAR_RECIPIENT=GCMFDGOMTOHAV5KOF645AT2WRL3EVHPAWWX37WPRB5D7UD663I72LKVF
 *
 *   forge script script/BridgePTToStellar.s.sol:BridgePTToStellarScript \
 *     --rpc-url https://ethereum-rpc.publicnode.com \
 *     --account "$EVM_KEYSTORE" \
 *     --broadcast --slow
 *
 * After broadcast, copy the tx hash from forge's '##### chain' summary
 * and append it to the Axelarscan URL printed by the script.
 */
contract BridgePTToStellarScript is Script {
    function _resolveDeployer() internal view returns (address) {
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) { return vm.addr(pk); } catch {}
        return vm.envAddress("EVM_DEPLOYER_ADDRESS");
    }

    function _isStellarAccount(string memory s) internal pure returns (bool) {
        bytes memory b = bytes(s);
        if (b.length != 56) return false;
        if (b[0] != bytes1("G")) return false;
        for (uint256 i = 1; i < 56; i++) {
            bytes1 c = b[i];
            bool isUpper = c >= bytes1("A") && c <= bytes1("Z");
            bool isBase32 = c >= bytes1("2") && c <= bytes1("7");
            if (!isUpper && !isBase32) return false;
        }
        return true;
    }

    function _chainNameForAxelar(uint256 id) internal pure returns (string memory) {
        if (id == 1)        return "ethereum";
        if (id == 8453)     return "base";
        if (id == 11155111) return "ethereum-sepolia";
        if (id == 84532)    return "base-sepolia";
        return "unknown";
    }

    function _axelarscanRoot(uint256 id) internal pure returns (string memory) {
        // testnet chains use the testnet scanner
        if (id == 11155111 || id == 84532 || id == 421614 || id == 11155420) {
            return "https://testnet.axelarscan.io/gmp/";
        }
        return "https://axelarscan.io/gmp/";
    }

    function run() public {
        address bridgeAddr = vm.envAddress("EVM_BRIDGE_ADDRESS");
        address pt = vm.envAddress("PT_ADDRESS");
        uint256 amount = vm.envUint("AMOUNT");
        string memory recipient = vm.envString("STELLAR_RECIPIENT");
        address refund = vm.envOr("REFUND_ADDRESS", address(0));
        uint256 minOut = vm.envOr("MIN_AMOUNT_OUT", uint256(0));
        uint256 gasValue = vm.envOr("GAS_VALUE", uint256(0));

        address deployer = _resolveDeployer();
        if (refund == address(0)) refund = deployer;

        require(
            _isStellarAccount(recipient),
            "STELLAR_RECIPIENT must be a 56-char G... Stellar account strkey"
        );

        PTBridge bridge = PTBridge(bridgeAddr);

        if (gasValue == 0) {
            uint256 estimate = bridge.estimateBridgeCost(pt, amount, recipient);
            gasValue = (estimate * 12) / 10;
            uint256 cap = 0.0005 ether;
            if (gasValue > cap) gasValue = cap;
            console2.log("Axelar gas estimate (wei):     ", estimate);
            console2.log("Axelar gas with 20% buffer:    ", gasValue);
            console2.log("Axelar gas (capped at 0.0005):  ", gasValue);
        }

        uint256 ptBalance = IERC20(pt).balanceOf(deployer);
        require(ptBalance >= amount, "Insufficient PT balance on deployer");
        require(
            deployer.balance >= gasValue,
            "Insufficient ETH balance for Axelar gas (set GAS_VALUE if you want to cap it)"
        );

        console2.log("=== Bridge PT -> Stellar ===");
        console2.log("Chain ID:           ", block.chainid);
        console2.log("Chain (Axelar name):", _chainNameForAxelar(block.chainid));
        console2.log("Bridge:             ", bridgeAddr);
        console2.log("PT:                 ", pt);
        console2.log("Amount (units):     ", amount);
        console2.log("Stellar recipient:  ", recipient);
        console2.log("Refund address:     ", refund);
        console2.log("Min amount out:     ", minOut);
        console2.log("Axelar gas (wei):   ", gasValue);
        console2.log("Deployer:           ", deployer);
        console2.log("");

        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            vm.startBroadcast(pk);
        } catch {
            vm.startBroadcast(deployer);
        }

        IERC20(pt).approve(bridgeAddr, amount);
        uint256 nonce = bridge.bridgeToStellar{value: gasValue}(
            pt,
            amount,
            recipient,
            refund,
            minOut
        );

        vm.stopBroadcast();

        console2.log("=== Submitted ===");
        console2.log("Bridge nonce:", nonce);
        console2.log("");
        console2.log("Follow cross-chain status on Axelarscan:");
        console2.log("  Copy the tx hash from forge's '##### <chain>' summary below,");
        console2.log("  then visit:");
        console2.log(string.concat("    ", _axelarscanRoot(block.chainid), "<TX_HASH>"));
    }
}
