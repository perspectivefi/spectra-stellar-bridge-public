// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {PTBridge} from "src/PTBridge.sol";
import {AxelarMessenger} from "src/adapters/AxelarMessenger.sol";
import {LayerZeroMessenger} from "src/adapters/LayerZeroMessenger.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";

/**
 * @title DeployProxyScript
 * @notice Deployment script for PT Bridge contracts using Transparent proxy + AccessManager
 * @dev Deploys AccessManager, implementation contracts, TransparentUpgradeableProxy, then configures.
 *
 * Usage:
 *   forge script script/DeployProxy.s.sol:DeployProxyScript \
 *     --rpc-url $RPC_URL \
 *     --broadcast
 */
contract DeployProxyScript is Script {
    // =============================================================
    //                       AXELAR ADDRESSES
    // =============================================================

    struct AxelarAddresses {
        address gateway;
        address gasService;
    }

    mapping(uint256 => AxelarAddresses) public axelarAddresses;

    // =============================================================
    //                       CONSTANTS
    // =============================================================

    // Stellar AxelarMessenger strkey on testnet. This is what the Axelar
    // relayer invokes `execute` on, AND what emits the outbound `call_contract`
    // event consumed by the EVM gateway. Used for both `setTrustedRemote` and
    // (as the outbound destination) `trustedRemotes[stellarChain]`.
    string public constant STELLAR_MESSENGER_ADDRESS_TESTNET =
        "CCFYIX4QBD4GGXHQ6UGU7HD3LJLGLSFT2QHU7L5AEX5XKAJWSDOXE4B3";

    // Stellar PtBridge strkey on testnet. Informational only (operator/UI use);
    // not part of the EVM bridge's wiring. The bridge talks to the messenger,
    // which in turn forwards into this contract on the Stellar side.
    string public constant STELLAR_BRIDGE_ADDRESS_TESTNET =
        "CCCR5ASTQ6UD5754HTYATKWRAREBJRVAYHD3GWCIMDHSRWDETGSWWTPC";

    string public constant STELLAR_CHAIN_TESTNET = "stellar-2026-q1-2";
    string public constant STELLAR_CHAIN_MAINNET = "stellar";

    // =============================================================
    //                    VIRTUAL GETTERS
    // =============================================================

    /// @notice Soroban strkey validator. Strkeys are base32 (RFC 4648):
    ///         contract type prefix 'C' + 55 chars from [A-Z2-7] = 56 total.
    /// @dev Rejects `.env` placeholders like "C..." or "PLACEHOLDER_..." that
    ///      would otherwise be silently wired as the trusted remote and break
    ///      cross-chain messages on first inbound delivery.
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

    /// @notice Stellar AxelarMessenger strkey. Used in cross-chain wiring
    ///         (`setTrustedRemote` / outbound destination).
    function getStellarMessengerAddress() public view virtual returns (string memory) {
        return STELLAR_MESSENGER_ADDRESS_TESTNET;
    }

    /// @notice Stellar PtBridge strkey. Informational only — not used by the
    ///         EVM bridge's wiring (the messenger is the cross-chain peer).
    function getStellarBridgeAddress() public view virtual returns (string memory) {
        return STELLAR_BRIDGE_ADDRESS_TESTNET;
    }

    function getStellarChain() public pure virtual returns (string memory) {
        return STELLAR_CHAIN_TESTNET;
    }

    // =============================================================
    //                         SETUP
    // =============================================================

    function setUp() public {
        // Ethereum Sepolia
        axelarAddresses[11155111] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6
        });
        // Arbitrum Sepolia
        axelarAddresses[421614] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6
        });
        // Base Sepolia
        axelarAddresses[84532] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6
        });
        // Polygon Amoy
        axelarAddresses[80002] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6
        });
        // Optimism Sepolia
        axelarAddresses[11155420] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6
        });
        // Base Mainnet
        axelarAddresses[8453] = AxelarAddresses({
            gateway: 0xe432150cce91c13a887f7D836923d5597adD8E31,
            gasService: 0x2d5d7d31F671F86C782533cc367F14109a082712
        });
        // Ethereum Mainnet — VERIFY before mainnet broadcast:
        // https://docs.axelar.dev/resources/contract-addresses/mainnet/
        axelarAddresses[1] = AxelarAddresses({
            gateway: 0x4F4495243837681061C4743b74B3eEdf548D56A5,
            gasService: 0x2d5d7d31F671F86C782533cc367F14109a082712
        });
    }

    // =============================================================
    //                       DEPLOYMENT
    // =============================================================

    // Foundry script runner's default tx.origin when no signer is configured.
    address internal constant _FOUNDRY_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

    /// @notice Resolve the deployer address for logging and admin/recipient
    ///         assignment. Readings from EVM_DEPLOYER_ADDRESS env or PRIVATE_KEY.
    /// @dev When signing via Foundry --account, msg.sender and tx.origin are
    ///      NOT populated during simulation — EVM_DEPLOYER_ADDRESS is mandatory.
    function _resolveDeployer() internal view virtual returns (address) {
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            return vm.addr(pk);
        } catch {
            address fromEnv = vm.envAddress("EVM_DEPLOYER_ADDRESS");
            require(fromEnv != address(0),
                "Set EVM_DEPLOYER_ADDRESS in .env or export PRIVATE_KEY");
            return fromEnv;
        }
    }

    function run() public virtual {
        uint256 chainId = block.chainid;
        address deployer = _resolveDeployer();

        AxelarAddresses memory axelar = axelarAddresses[chainId];
        require(axelar.gateway != address(0), "Unsupported chain");

        console2.log("=== Spectra PT Bridge Deployment ===");
        console2.log("Chain ID:", chainId);
        console2.log("Deployer:", deployer);
        console2.log("Axelar Gateway:", axelar.gateway);
        console2.log("Axelar Gas Service:", axelar.gasService);
        console2.log("");

        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            vm.startBroadcast(pk);
        } catch {
            vm.startBroadcast();
        }

        // ---------------------------------------------------------
        // Step 1: AccessManager — reuse if EVM_ACCESS_MANAGER is set,
        //         otherwise deploy a new one.
        // ---------------------------------------------------------
        AccessManager manager;
        try vm.envAddress("EVM_ACCESS_MANAGER") returns (address existing) {
            require(existing.code.length > 0, "EVM_ACCESS_MANAGER has no code at the given address");
            manager = AccessManager(existing);
            console2.log("1. Reusing AccessManager:", existing);
        } catch {
            console2.log("1. Deploying AccessManager...");
            manager = new AccessManager(deployer);
            console2.log("   AccessManager:", address(manager));
        }

        // ---------------------------------------------------------
        // Step 2: Deploy AxelarMessenger Implementation + Proxy
        // ---------------------------------------------------------
        console2.log("2. Deploying AxelarMessenger...");
        AxelarMessenger messengerImpl = new AxelarMessenger();
        console2.log("   Implementation:", address(messengerImpl));

        bytes memory messengerInitData = abi.encodeWithSelector(
            AxelarMessenger.initialize.selector,
            axelar.gateway,
            axelar.gasService,
            address(manager)
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl),
            deployer,
            messengerInitData
        );
        AxelarMessenger messenger = AxelarMessenger(address(messengerProxy));
        console2.log("   Proxy:", address(messenger));

        // ---------------------------------------------------------
        // Step 3: Deploy WrappedStellarPT Beacon
        // ---------------------------------------------------------
        console2.log("3. Deploying WrappedStellarPT Beacon...");
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), deployer);
        console2.log("   Implementation:", address(wrappedPtImpl));
        console2.log("   Beacon:", address(beacon));

        // ---------------------------------------------------------
        // Step 4: Deploy PTBridge Implementation + Proxy
        // ---------------------------------------------------------
        console2.log("4. Deploying PTBridge...");
        PTBridge bridgeImpl = new PTBridge();
        console2.log("   Implementation:", address(bridgeImpl));

        bytes memory bridgeInitData = abi.encodeWithSelector(
            PTBridge.initialize.selector,
            address(manager),
            address(beacon)
        );
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl),
            deployer,
            bridgeInitData
        );
        PTBridge bridge = PTBridge(address(bridgeProxy));
        console2.log("   Proxy:", address(bridge));

        // ---------------------------------------------------------
        // Step 5: Configure Contracts
        // ---------------------------------------------------------
        console2.log("5. Configuring contracts...");

        messenger.setBridge(address(bridge));
        console2.log("   - Messenger bridge set");

        // The Stellar AxelarMessenger is both the inbound trusted source (it
        // emits `call_contract` on Stellar) and the outbound destination (it
        // implements `execute` per the AxelarExecutable interface — the
        // PtBridge does not). `trustedRemote` is read on outbound and matched
        // against the inbound `source_address`.
        string memory stellarMessenger = getStellarMessengerAddress();
        string memory stellarChain_ = getStellarChain();
        bridge.setStellarChain(stellarChain_);
        bridge.migrateMessenger(address(messenger), stellarMessenger);
        console2.log("   - Stellar chain identifier set:", stellarChain_);
        console2.log("   - Bridge messenger + trusted remote set:", stellarMessenger);
        console2.log("   - Stellar PtBridge (informational):", getStellarBridgeAddress());

        // Note: Fees default to 0. Configure post-deployment via AccessManager.
        // Note: Upgrades are handled through ProxyAdmin (created by TransparentUpgradeableProxy).

        vm.stopBroadcast();

        // ---------------------------------------------------------
        // Summary — copy-paste into spectra-contracts-configs
        // ---------------------------------------------------------
        console2.log("");
        console2.log("=== DEPLOYMENT RECAP ===");
        console2.log("AccessManager:", address(manager));
        console2.log("AxelarMessenger.impl:", address(messengerImpl));
        console2.log("AxelarMessenger.proxy:", address(messenger));
        console2.log("AxelarMessenger.admin:", _readEip1967Admin(address(messengerProxy)));
        console2.log("PTBridge.impl:", address(bridgeImpl));
        console2.log("PTBridge.proxy:", address(bridge));
        console2.log("PTBridge.admin:", _readEip1967Admin(address(bridgeProxy)));
        console2.log("WrappedStellarPT.impl:", address(wrappedPtImpl));
        console2.log("WrappedStellarPT.beacon:", address(beacon));
        console2.log("Stellar trustedRemote:", stellarMessenger);
        console2.log("");
        console2.log("Next: make set-trusted-remote EVM_CHAIN=<name> EVM_BRIDGE=<PTBridge.proxy>");
    }

    // EIP-1967 admin slot: bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)
    bytes32 internal constant _EIP1967_ADMIN_SLOT =
        0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function _readEip1967Admin(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, _EIP1967_ADMIN_SLOT))));
    }

    function _chainName(uint256 id) internal pure returns (string memory) {
        if (id == 1)        return "ethereum";
        if (id == 8453)     return "base";
        if (id == 11155111) return "sepolia";
        if (id == 84532)    return "base-sepolia";
        if (id == 421614)   return "arbitrum-sepolia";
        if (id == 11155420) return "optimism-sepolia";
        return "unknown";
    }
}

/**
 * @title DeployTestnet
 * @notice Deploy to all supported testnets
 */
contract DeployTestnet is DeployProxyScript {
    function run() public override {
        super.run();
    }
}

/**
 * @title DeploySepoliaScript
 * @notice Specialized deployment script for Sepolia testnet
 */
contract DeploySepoliaScript is DeployProxyScript {
    uint256 public constant SEPOLIA_CHAIN_ID = 11155111;
    address public constant SEPOLIA_GATEWAY = 0xe432150cce91c13a887f7D836923d5597adD8E31;
    address public constant SEPOLIA_GAS_SERVICE = 0xbE406F0189A0B4cf3A05C286473D23791Dd44Cc6;

    function run() public override {
        require(block.chainid == SEPOLIA_CHAIN_ID, "Must run on Sepolia (chainId 11155111)");

        console2.log("=== Sepolia Testnet Deployment ===");
        console2.log("Verifying Axelar contract addresses...");
        require(SEPOLIA_GATEWAY.code.length > 0, "Axelar Gateway not deployed on Sepolia");
        require(SEPOLIA_GAS_SERVICE.code.length > 0, "Axelar Gas Service not deployed on Sepolia");
        console2.log("Axelar contracts verified!");
        console2.log("");

        super.run();

        console2.log("");
        console2.log("=== Sepolia Deployment Complete ===");
        console2.log("Monitor transactions on Axelarscan: https://testnet.axelarscan.io");
    }
}

/**
 * @title DeployArbitrumSepoliaScript
 */
contract DeployArbitrumSepoliaScript is DeployProxyScript {
    uint256 public constant ARBITRUM_SEPOLIA_CHAIN_ID = 421614;

    function run() public override {
        require(block.chainid == ARBITRUM_SEPOLIA_CHAIN_ID, "Must run on Arbitrum Sepolia");
        super.run();
    }
}

/**
 * @title DeployBaseSepoliaScript
 */
contract DeployBaseSepoliaScript is DeployProxyScript {
    uint256 public constant BASE_SEPOLIA_CHAIN_ID = 84532;

    function run() public override {
        require(block.chainid == BASE_SEPOLIA_CHAIN_ID, "Must run on Base Sepolia");
        super.run();
    }
}

// =============================================================
//                    MAINNET DEPLOYMENT SCRIPTS
// =============================================================

/**
 * @title DeployBaseScript
 * @notice Specialized deployment script for Base mainnet
 */
contract DeployBaseScript is DeployProxyScript {
    uint256 public constant BASE_CHAIN_ID = 8453;
    address public constant BASE_GATEWAY = 0xe432150cce91c13a887f7D836923d5597adD8E31;
    address public constant BASE_GAS_SERVICE = 0x2d5d7d31F671F86C782533cc367F14109a082712;
    string public constant STELLAR_MESSENGER_ADDRESS_MAINNET =
        "PLACEHOLDER_STELLAR_MAINNET_MESSENGER_ADDRESS";
    string public constant STELLAR_BRIDGE_ADDRESS_MAINNET =
        "PLACEHOLDER_STELLAR_MAINNET_BRIDGE_ADDRESS";

    function getStellarMessengerAddress() public view override returns (string memory) {
        string memory envAddr = vm.envString("STELLAR_MAINNET_MESSENGER");
        require(
            _isValidStrkey(envAddr),
            "STELLAR_MAINNET_MESSENGER must be a 56-char C... strkey (set it in .env from deployment-mainnet.json)"
        );
        return envAddr;
    }

    function getStellarBridgeAddress() public view override returns (string memory) {
        string memory envAddr = vm.envString("STELLAR_MAINNET_BRIDGE");
        require(
            _isValidStrkey(envAddr),
            "STELLAR_MAINNET_BRIDGE must be a 56-char C... strkey (set it in .env from deployment-mainnet.json)"
        );
        return envAddr;
    }

    function getStellarChain() public pure override returns (string memory) {
        return STELLAR_CHAIN_MAINNET;
    }

    function run() public override {
        require(block.chainid == BASE_CHAIN_ID, "Must run on Base mainnet (chainId 8453)");

        console2.log("=== Base Mainnet Deployment ===");
        console2.log("IMPORTANT: This is a MAINNET deployment!");
        console2.log("");

        require(BASE_GATEWAY.code.length > 0, "Axelar Gateway not deployed on Base");
        require(BASE_GAS_SERVICE.code.length > 0, "Axelar Gas Service not deployed on Base");

        string memory stellarMessenger = getStellarMessengerAddress();
        if (keccak256(bytes(stellarMessenger)) == keccak256(bytes(STELLAR_MESSENGER_ADDRESS_MAINNET))) {
            console2.log("WARNING: Using placeholder Stellar messenger address!");
        }

        super.run();

        console2.log("");
        console2.log("=== Base Mainnet Deployment Complete ===");
        console2.log("NEXT STEPS:");
        console2.log("1. Verify contracts on Basescan");
        console2.log("2. Update trusted remote when Stellar mainnet messenger is deployed");
        console2.log("3. Configure fees via AccessManager");
        console2.log("4. Transfer AccessManager admin to multisig");
    }
}

/**
 * @title DeployEthereumScript
 * @notice Specialized deployment script for Ethereum mainnet
 */
contract DeployEthereumScript is DeployProxyScript {
    uint256 public constant ETHEREUM_CHAIN_ID = 1;
    address public constant ETHEREUM_GATEWAY = 0x4F4495243837681061C4743b74B3eEdf548D56A5;
    address public constant ETHEREUM_GAS_SERVICE = 0x2d5d7d31F671F86C782533cc367F14109a082712;
    string public constant STELLAR_MESSENGER_ADDRESS_MAINNET =
        "PLACEHOLDER_STELLAR_MAINNET_MESSENGER_ADDRESS";
    string public constant STELLAR_BRIDGE_ADDRESS_MAINNET =
        "PLACEHOLDER_STELLAR_MAINNET_BRIDGE_ADDRESS";

    function getStellarMessengerAddress() public view override returns (string memory) {
        string memory envAddr = vm.envString("STELLAR_MAINNET_MESSENGER");
        require(
            _isValidStrkey(envAddr),
            "STELLAR_MAINNET_MESSENGER must be a 56-char C... strkey (set it in .env from deployment-mainnet.json)"
        );
        return envAddr;
    }

    function getStellarBridgeAddress() public view override returns (string memory) {
        string memory envAddr = vm.envString("STELLAR_MAINNET_BRIDGE");
        require(
            _isValidStrkey(envAddr),
            "STELLAR_MAINNET_BRIDGE must be a 56-char C... strkey (set it in .env from deployment-mainnet.json)"
        );
        return envAddr;
    }

    function getStellarChain() public pure override returns (string memory) {
        return STELLAR_CHAIN_MAINNET;
    }

    function run() public override {
        require(block.chainid == ETHEREUM_CHAIN_ID, "Must run on Ethereum mainnet (chainId 1)");

        console2.log("=== Ethereum Mainnet Deployment ===");
        console2.log("IMPORTANT: This is a MAINNET deployment!");
        console2.log("");

        require(ETHEREUM_GATEWAY.code.length > 0, "Axelar Gateway not deployed on Ethereum");
        require(ETHEREUM_GAS_SERVICE.code.length > 0, "Axelar Gas Service not deployed on Ethereum");

        string memory stellarMessenger = getStellarMessengerAddress();
        if (keccak256(bytes(stellarMessenger)) == keccak256(bytes(STELLAR_MESSENGER_ADDRESS_MAINNET))) {
            console2.log("WARNING: Using placeholder Stellar messenger address!");
        }

        super.run();

        console2.log("");
        console2.log("=== Ethereum Mainnet Deployment Complete ===");
        console2.log("NEXT STEPS:");
        console2.log("1. Verify contracts on Etherscan");
        console2.log("2. Update trusted remote when Stellar mainnet messenger is deployed");
        console2.log("3. Configure fees via AccessManager");
        console2.log("4. Transfer AccessManager admin to multisig");
    }
}

// =============================================================
//                  LAYERZERO DEPLOYMENT SCRIPTS
// =============================================================

/**
 * @title DeployWithLayerZeroScript
 * @notice Deployment script using LayerZero V2 as the messaging layer
 */
contract DeployWithLayerZeroScript is Script {
    mapping(uint256 => address) public lzEndpoints;

    string public constant STELLAR_CHAIN = "stellar";
    string public constant STELLAR_MESSENGER_ADDRESS =
        "CD2L5LRQZAJPNKBXSZP25H6QSAJLTNIOZZK6OMXSWZNYHTSUC53CM4LW";

    function setUp() public {
        lzEndpoints[1] = 0x1a44076050125825900e736c501f859c50fE728c;
        lzEndpoints[11155111] = 0x6EDCE65403992e310A62460808c4b910D972f10f;
        lzEndpoints[42161] = 0x1a44076050125825900e736c501f859c50fE728c;
        lzEndpoints[421614] = 0x6EDCE65403992e310A62460808c4b910D972f10f;
        lzEndpoints[8453] = 0x1a44076050125825900e736c501f859c50fE728c;
        lzEndpoints[84532] = 0x6EDCE65403992e310A62460808c4b910D972f10f;
        lzEndpoints[10] = 0x1a44076050125825900e736c501f859c50fE728c;
        lzEndpoints[137] = 0x1a44076050125825900e736c501f859c50fE728c;
    }

    address internal constant _FOUNDRY_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

    function _startBroadcast() internal returns (address deployer) {
        try vm.envUint("PRIVATE_KEY") returns (uint256 pk) {
            deployer = vm.addr(pk);
            vm.startBroadcast(pk);
            return deployer;
        } catch {}
        vm.startBroadcast();
        deployer = tx.origin;
        require(
            deployer != _FOUNDRY_DEFAULT_SENDER && deployer != address(0),
            "Pass --account <alias> or export PRIVATE_KEY"
        );
    }

    function run() public virtual {
        uint256 chainId = block.chainid;

        address lzEndpoint = lzEndpoints[chainId];
        try vm.envAddress("LZ_ENDPOINT") returns (address envEndpoint) {
            lzEndpoint = envEndpoint;
        } catch {}
        require(lzEndpoint != address(0), "No LZ endpoint for this chain");

        address deployer = _startBroadcast();

        console2.log("=== Spectra PT Bridge (LayerZero) Deployment ===");
        console2.log("Chain ID:", chainId);
        console2.log("Deployer:", deployer);
        console2.log("LZ Endpoint:", lzEndpoint);
        console2.log("");

        // 1. AccessManager — reuse if EVM_ACCESS_MANAGER is set.
        AccessManager manager;
        try vm.envAddress("EVM_ACCESS_MANAGER") returns (address existing) {
            require(existing.code.length > 0, "EVM_ACCESS_MANAGER has no code");
            manager = AccessManager(existing);
            console2.log("1. Reusing AccessManager:", existing);
        } catch {
            console2.log("1. Deploying AccessManager...");
            manager = new AccessManager(deployer);
            console2.log("   AccessManager:", address(manager));
        }

        // 2. Deploy LayerZeroMessenger
        console2.log("2. Deploying LayerZeroMessenger...");
        LayerZeroMessenger messengerImpl = new LayerZeroMessenger();
        bytes memory messengerInitData = abi.encodeWithSelector(
            LayerZeroMessenger.initialize.selector,
            lzEndpoint,
            address(manager)
        );
        TransparentUpgradeableProxy messengerProxy = new TransparentUpgradeableProxy(
            address(messengerImpl), deployer, messengerInitData
        );
        LayerZeroMessenger messenger = LayerZeroMessenger(address(messengerProxy));
        console2.log("   Proxy:", address(messenger));

        // 3. Deploy WrappedStellarPT Beacon
        console2.log("3. Deploying WrappedStellarPT Beacon...");
        WrappedStellarPT wrappedPtImpl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(wrappedPtImpl), deployer);
        console2.log("   Beacon:", address(beacon));

        // 4. Deploy PTBridge
        console2.log("4. Deploying PTBridge...");
        PTBridge bridgeImpl = new PTBridge();
        bytes memory bridgeInitData = abi.encodeWithSelector(
            PTBridge.initialize.selector,
            address(manager),
            address(beacon)
        );
        TransparentUpgradeableProxy bridgeProxy = new TransparentUpgradeableProxy(
            address(bridgeImpl), deployer, bridgeInitData
        );
        PTBridge bridge = PTBridge(address(bridgeProxy));
        console2.log("   Proxy:", address(bridge));

        // 5. Configure
        console2.log("5. Configuring contracts...");
        messenger.setBridge(address(bridge));
        bridge.setStellarChain(STELLAR_CHAIN);
        bridge.migrateMessenger(address(messenger), STELLAR_MESSENGER_ADDRESS);

        messenger.setChainToEid(STELLAR_CHAIN, _getStellarEid());

        try vm.envBytes32("STELLAR_LZ_PEER") returns (bytes32 peer) {
            if (peer != bytes32(0)) {
                messenger.setPeer(_getStellarEid(), peer);
                console2.log("   - LZ peer set for Stellar");
            }
        } catch {}

        console2.log("   - Configuration complete");

        vm.stopBroadcast();

        console2.log("");
        console2.log("=== Deployment Summary ===");
        console2.log("AccessManager:", address(manager));
        console2.log("LayerZeroMessenger Implementation:", address(messengerImpl));
        console2.log("LayerZeroMessenger Proxy:", address(messenger));
        console2.log("PTBridge Implementation:", address(bridgeImpl));
        console2.log("PTBridge Proxy:", address(bridge));
        console2.log("WrappedStellarPT Beacon:", address(beacon));
    }

    function _getStellarEid() internal view returns (uint32) {
        try vm.envUint("STELLAR_LZ_EID") returns (uint256 eid) {
            return uint32(eid);
        } catch {
            return 0;
        }
    }
}
