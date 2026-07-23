// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Script, console2} from "forge-std/Script.sol";
import {MockPrincipalToken} from "test/mocks/MockPrincipalToken.sol";

contract DeployMockPTScript is Script {
    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerPrivateKey);

        // Deploy mock PT with 1 year maturity
        MockPrincipalToken pt = new MockPrincipalToken(
            "Test Principal Token",
            "tPT",
            18,
            block.timestamp + 365 days,
            address(0x1) // mock underlying
        );

        // Mint some tokens to deployer
        address deployer = vm.addr(deployerPrivateKey);
        pt.mint(deployer, 1000e18);

        vm.stopBroadcast();

        console2.log("Mock PT deployed:", address(pt));
        console2.log("Minted 1000 tPT to:", deployer);
    }
}
