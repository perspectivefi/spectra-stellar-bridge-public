// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {PTBridge} from "src/PTBridge.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title TestnetIntegrationScript
 * @notice Integration test script for testing bridge operations on testnets
 * @dev This script sends actual test transactions against deployed testnet contracts
 *
 * Usage:
 *   # Test bridge to Stellar
 *   forge script script/TestnetIntegration.s.sol:TestBridgeToStellar \
 *     --rpc-url $SEPOLIA_RPC_URL \
 *     --broadcast
 *
 *   # Query bridge status
 *   forge script script/TestnetIntegration.s.sol:QueryBridgeStatus \
 *     --rpc-url $SEPOLIA_RPC_URL
 *
 * Environment variables:
 *   PRIVATE_KEY - Tester's private key
 *   BRIDGE_ADDRESS - Deployed PTBridge proxy address
 *   PT_ADDRESS - Principal Token address to test with
 *   STELLAR_RECIPIENT - Stellar address to receive bridged tokens
 *
 * Note: This script uses real testnet tokens. Ensure you have:
 *   1. Testnet ETH for gas
 *   2. Testnet PT tokens to bridge
 */

/**
 * @title TestBridgeToStellar
 * @notice Sends a test bridge transaction from EVM to Stellar
 */
contract TestBridgeToStellar is Script {
    /// @notice Default test amount (1 token with 18 decimals)
    uint128 public constant DEFAULT_AMOUNT = 1e18;

    /// @notice Default gas payment for Axelar
    uint256 public constant DEFAULT_GAS_PAYMENT = 0.01 ether;

    function run() public {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        address tester = vm.addr(privateKey);
        address bridgeAddress = vm.envAddress("BRIDGE_ADDRESS");
        address ptAddress = vm.envAddress("PT_ADDRESS");
        string memory stellarRecipient = vm.envString("STELLAR_RECIPIENT");

        // Optional: custom amount
        uint128 amount = uint128(vm.envOr("BRIDGE_AMOUNT", uint256(DEFAULT_AMOUNT)));
        uint256 gasPayment = vm.envOr("GAS_PAYMENT", DEFAULT_GAS_PAYMENT);

        PTBridge bridge = PTBridge(bridgeAddress);
        IERC20 pt = IERC20(ptAddress);

        console2.log("=== Testnet Bridge Integration Test ===");
        console2.log("Network:", block.chainid);
        console2.log("Tester:", tester);
        console2.log("Bridge:", bridgeAddress);
        console2.log("PT Token:", ptAddress);
        console2.log("Amount:", amount);
        console2.log("Stellar Recipient:", stellarRecipient);
        console2.log("");

        // Check balances
        uint256 ptBalance = pt.balanceOf(tester);
        uint256 ethBalance = tester.balance;

        console2.log("Pre-flight checks:");
        console2.log("  PT Balance:", ptBalance);
        console2.log("  ETH Balance:", ethBalance);
        console2.log("  Required PT:", amount);
        console2.log("  Required ETH:", gasPayment);

        require(ptBalance >= amount, "Insufficient PT balance");
        require(ethBalance >= gasPayment, "Insufficient ETH for gas");

        // Check allowance
        uint256 allowance = pt.allowance(tester, bridgeAddress);
        console2.log("  Current Allowance:", allowance);

        vm.startBroadcast(privateKey);

        // Approve if needed
        if (allowance < amount) {
            console2.log("");
            console2.log("Approving PT tokens...");
            pt.approve(bridgeAddress, type(uint256).max);
            console2.log("  Approved!");
        }

        // Estimate cost
        uint256 estimatedCost = bridge.estimateBridgeCost(ptAddress, amount, stellarRecipient);
        console2.log("");
        console2.log("Estimated bridge cost:", estimatedCost);

        // Use the higher of estimated cost and default gas payment
        uint256 actualGasPayment = estimatedCost > gasPayment ? estimatedCost : gasPayment;
        console2.log("Using gas payment:", actualGasPayment);

        // Execute bridge
        console2.log("");
        console2.log("Executing bridge transaction...");

        uint256 nonce = bridge.bridgeToStellar{value: actualGasPayment}(
            ptAddress,
            amount,
            stellarRecipient
        , msg.sender, 0);

        vm.stopBroadcast();

        console2.log("");
        console2.log("=== Bridge Transaction Submitted ===");
        console2.log("Nonce:", nonce);
        console2.log("");
        console2.log("Next steps:");
        console2.log("1. Wait for Axelar to relay the message (1-5 minutes on testnet)");
        console2.log("2. Monitor on Axelarscan: https://testnet.axelarscan.io");
        console2.log("3. Check Stellar recipient balance after relay completes");
    }
}

/**
 * @title QueryBridgeStatus
 * @notice Queries the status of bridge contracts and pending requests
 */
contract QueryBridgeStatus is Script {
    function run() public view {
        address bridgeAddress = vm.envAddress("BRIDGE_ADDRESS");

        PTBridge bridge = PTBridge(bridgeAddress);

        console2.log("=== Bridge Status Query ===");
        console2.log("Bridge Address:", bridgeAddress);
        console2.log("Network:", block.chainid);
        console2.log("");

        // Basic info
        console2.log("Contract Info:");
        console2.log("  Messenger:", address(bridge.messenger()));
        console2.log("  Stellar Bridge:", bridge.trustedRemote());
        console2.log("");

        // Fee info
        console2.log("Fee Configuration:");
        console2.log("  Bridge Fee BPS:", bridge.bridgeFeeBps());
        console2.log("  Bridge Back Fee BPS:", bridge.bridgeBackFeeBps());
        console2.log("  Fee Recipient:", bridge.feeRecipient());
        console2.log("  Max Fee BPS:", bridge.MAX_FEE_BPS());
        console2.log("");

        // Rate limit info
        console2.log("Rate Limiting:");
        console2.log("  Window (seconds):", bridge.rateLimitWindow());
        console2.log("");

        // Trusted remotes
        console2.log("Trusted Remotes:");
        string memory stellarRemote = bridge.trustedRemote();
        console2.log("  stellar-2026-q1-2:", bytes(stellarRemote).length > 0 ? stellarRemote : "(not set)");

        // If PT_ADDRESS is provided, show locked balance
        try vm.envAddress("PT_ADDRESS") returns (address ptAddress) {
            console2.log("");
            console2.log("PT Status (", ptAddress, "):");
            console2.log("  Locked Balance:", bridge.lockedBalance(ptAddress));
            console2.log("  Fees Collected:", bridge.feesCollected(ptAddress));

            (int128 limit, int128 used, uint256 windowEnd) = bridge.getRateLimitStatus(ptAddress);
            if (limit > 0) {
                console2.log("  Rate Limit:", limit);
                console2.log("  Used:", used);
                console2.log("  Window Ends:", windowEnd);
            } else {
                console2.log("  Rate Limit: (none)");
            }
        } catch {}

    }
}

/**
 * @title TestMultipleBridges
 * @notice Sends multiple test bridge transactions for stress testing
 */
contract TestMultipleBridges is Script {
    function run() public {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        address bridgeAddress = vm.envAddress("BRIDGE_ADDRESS");
        address ptAddress = vm.envAddress("PT_ADDRESS");
        string memory stellarRecipient = vm.envString("STELLAR_RECIPIENT");

        uint256 numBridges = vm.envOr("NUM_BRIDGES", uint256(3));
        uint128 amountPerBridge = uint128(vm.envOr("AMOUNT_PER_BRIDGE", uint256(1e17))); // 0.1 token
        uint256 gasPayment = vm.envOr("GAS_PAYMENT", uint256(0.01 ether));

        PTBridge bridge = PTBridge(bridgeAddress);
        IERC20 pt = IERC20(ptAddress);

        console2.log("=== Multiple Bridge Test ===");
        console2.log("Number of bridges:", numBridges);
        console2.log("Amount per bridge:", amountPerBridge);
        console2.log("");

        vm.startBroadcast(privateKey);

        // Approve total amount
        uint256 totalAmount = numBridges * uint256(amountPerBridge);
        pt.approve(bridgeAddress, totalAmount);

        uint256[] memory nonces = new uint256[](numBridges);

        for (uint256 i = 0; i < numBridges; i++) {
            console2.log("Bridge", i + 1, "of", numBridges);

            nonces[i] = bridge.bridgeToStellar{value: gasPayment}(
                ptAddress,
                amountPerBridge,
                stellarRecipient
            , msg.sender, 0);

            console2.log("  Nonce:", nonces[i]);
        }

        vm.stopBroadcast();

        console2.log("");
        console2.log("=== All Bridges Submitted ===");
        console2.log("Total Amount Bridged:", totalAmount);
        console2.log("Total Gas Used:", numBridges * gasPayment);
    }
}

/**
 * @title EstimateBridgeCosts
 * @notice Estimates costs for bridge operations without executing
 */
contract EstimateBridgeCosts is Script {
    function run() public view {
        address bridgeAddress = vm.envAddress("BRIDGE_ADDRESS");
        address ptAddress = vm.envAddress("PT_ADDRESS");
        string memory stellarRecipient = vm.envOr("STELLAR_RECIPIENT", string("GDQERENWDDSQZS7R7WKHZI3BSOYMV3FSWR7TFUYFTKQ447PIX6NREOJM"));

        PTBridge bridge = PTBridge(bridgeAddress);

        console2.log("=== Bridge Cost Estimation ===");
        console2.log("");

        // Test different amounts
        uint128[] memory amounts = new uint128[](5);
        amounts[0] = 1e18;      // 1 token
        amounts[1] = 10e18;     // 10 tokens
        amounts[2] = 100e18;    // 100 tokens
        amounts[3] = 1000e18;   // 1,000 tokens
        amounts[4] = 10000e18;  // 10,000 tokens

        console2.log("Amount (tokens) | Gas Cost (finney) | Fee (tokens)");
        console2.log("----------------|-------------------|-------------");

        for (uint256 i = 0; i < amounts.length; i++) {
            uint256 gasCost = bridge.estimateBridgeCost(ptAddress, amounts[i], stellarRecipient);
            (uint256 feeAmount, ) = bridge.calculateBridgeFee(amounts[i]);

            console2.log("Amount:", uint256(amounts[i]) / 1e18);
            console2.log("  Gas Cost (finney):", gasCost / 1e15);
            console2.log("  Fee (tokens):", feeAmount / 1e18);
        }
    }
}

/**
 * @title SimulateReceive
 * @notice Simulates receiving a message from Stellar (for testing purposes)
 * @dev This is for local testing only - cannot be used on actual testnets
 *      without being the messenger contract
 */
contract SimulateReceive is Script {
    function run() public {
        // This script is for documentation/local testing purposes only
        // On actual testnets, messages are received via Axelar relay

        console2.log("=== Receive Simulation ===");
        console2.log("");
        console2.log("Note: This script cannot be run on public testnets.");
        console2.log("Messages from Stellar are received automatically via Axelar relay.");
        console2.log("");
        console2.log("To test the receive flow:");
        console2.log("1. Bridge tokens from Stellar to EVM");
        console2.log("2. Wait for Axelar relay (1-5 minutes)");
        console2.log("3. Check your EVM wallet for received PT tokens");
        console2.log("");
        console2.log("Monitor relay progress on: https://testnet.axelarscan.io");
    }
}

/**
 * @title SetupTestPT
 * @notice Helper script to setup a mock PT for testing
 * @dev Deploys a simple ERC20 token that simulates a Principal Token
 */
contract SetupTestPT is Script {
    function run() public {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        address tester = vm.addr(privateKey);

        console2.log("=== Test PT Setup ===");
        console2.log("");
        console2.log("For testnet integration testing, you need a PT token.");
        console2.log("");
        console2.log("Options:");
        console2.log("1. Deploy the MockPrincipalToken from test/mocks/");
        console2.log("2. Use an existing testnet PT from Spectra's testnet deployment");
        console2.log("3. Use any ERC20 with maturity() and underlying() functions");
        console2.log("");
        console2.log("To deploy a mock PT:");
        console2.log("  forge create test/mocks/MockPrincipalToken.sol:MockPrincipalToken \\");
        console2.log("    --rpc-url $RPC_URL \\");
        console2.log("    --private-key $PRIVATE_KEY \\");
        console2.log("    --constructor-args 'Test-PT' 'TPT' 18 1735689600", tester);
    }
}
