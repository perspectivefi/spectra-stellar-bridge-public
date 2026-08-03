// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";
import {WrappedStellarPT} from "src/WrappedStellarPT.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";

contract WrappedStellarPTTest is Test {
    WrappedStellarPT public token;
    address public bridge = address(0xB);
    address public user = address(0x1);
    address public attacker = address(0xBAD);

    string constant NAME = "Wrapped Stellar sPT-XLM";
    string constant SYMBOL = "wsPT-XLM";
    uint8 constant DECIMALS = 7;
    uint256 constant MATURITY = 1735689600;
    string constant STELLAR_PT_ADDR = "CAXMG3N7E5ELQ7B3Q2REP4ZQUZ4ERZ33OZJN6MO26DFW4LT4OJHC7ZOO";

    function setUp() public {
        WrappedStellarPT impl = new WrappedStellarPT();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(impl), address(this));

        bytes memory initData = abi.encodeCall(
            WrappedStellarPT.initialize,
            (NAME, SYMBOL, DECIMALS, MATURITY, STELLAR_PT_ADDR, bridge)
        );
        BeaconProxy proxy = new BeaconProxy(address(beacon), initData);
        token = WrappedStellarPT(address(proxy));
    }

    // =============================================================
    //                      INITIALIZATION
    // =============================================================

    function test_Initialize() public view {
        assertEq(token.name(), NAME);
        assertEq(token.symbol(), SYMBOL);
        assertEq(token.decimals(), DECIMALS);
        assertEq(token.maturity(), MATURITY);
        assertEq(token.stellarPtAddress(), STELLAR_PT_ADDR);
        assertEq(token.bridge(), bridge);
        assertEq(token.totalSupply(), 0);
    }

    function test_Initialize_CannotReinitialize() public {
        vm.expectRevert(); // InvalidInitialization
        token.initialize(NAME, SYMBOL, DECIMALS, MATURITY, STELLAR_PT_ADDR, bridge);
    }

    // =============================================================
    //                         MINT
    // =============================================================

    function test_Mint_Success() public {
        vm.prank(bridge);
        token.mint(user, 1000e7);

        assertEq(token.balanceOf(user), 1000e7);
        assertEq(token.totalSupply(), 1000e7);
    }

    function test_Mint_RevertsWhenNotBridge() public {
        vm.prank(attacker);
        vm.expectRevert(WrappedStellarPT.OnlyBridge.selector);
        token.mint(user, 1000e7);
    }

    function test_Mint_RevertsWhenNotBridge_FromUser() public {
        vm.prank(user);
        vm.expectRevert(WrappedStellarPT.OnlyBridge.selector);
        token.mint(user, 1000e7);
    }

    function test_Mint_ZeroAmount() public {
        vm.prank(bridge);
        token.mint(user, 0);
        assertEq(token.balanceOf(user), 0);
    }

    function test_Mint_ToZeroAddress_Reverts() public {
        vm.prank(bridge);
        vm.expectRevert(); // ERC20InvalidReceiver(address(0))
        token.mint(address(0), 100);
    }

    function test_Mint_MultipleTimes() public {
        vm.startPrank(bridge);
        token.mint(user, 100e7);
        token.mint(user, 200e7);
        token.mint(attacker, 50e7);
        vm.stopPrank();

        assertEq(token.balanceOf(user), 300e7);
        assertEq(token.balanceOf(attacker), 50e7);
        assertEq(token.totalSupply(), 350e7);
    }

    // =============================================================
    //                         BURN
    // =============================================================

    function test_Burn_Success() public {
        vm.prank(bridge);
        token.mint(user, 1000e7);

        vm.prank(bridge);
        token.burn(user, 400e7);

        assertEq(token.balanceOf(user), 600e7);
        assertEq(token.totalSupply(), 600e7);
    }

    function test_Burn_RevertsWhenNotBridge() public {
        vm.prank(bridge);
        token.mint(user, 1000e7);

        vm.prank(attacker);
        vm.expectRevert(WrappedStellarPT.OnlyBridge.selector);
        token.burn(user, 500e7);
    }

    function test_Burn_RevertsWhenNotBridge_FromTokenHolder() public {
        vm.prank(bridge);
        token.mint(user, 1000e7);

        // Even the token holder cannot burn their own tokens
        vm.prank(user);
        vm.expectRevert(WrappedStellarPT.OnlyBridge.selector);
        token.burn(user, 500e7);
    }

    function test_Burn_RevertsOnInsufficientBalance() public {
        vm.prank(bridge);
        token.mint(user, 100e7);

        vm.prank(bridge);
        vm.expectRevert(); // ERC20InsufficientBalance
        token.burn(user, 101e7);
    }

    function test_Burn_ZeroAmount() public {
        vm.prank(bridge);
        token.mint(user, 100e7);

        vm.prank(bridge);
        token.burn(user, 0);
        assertEq(token.balanceOf(user), 100e7);
    }

    function test_Burn_EntireBalance() public {
        vm.prank(bridge);
        token.mint(user, 100e7);

        vm.prank(bridge);
        token.burn(user, 100e7);

        assertEq(token.balanceOf(user), 0);
        assertEq(token.totalSupply(), 0);
    }

    // =============================================================
    //                    ERC20 FUNCTIONALITY
    // =============================================================

    function test_Transfer() public {
        vm.prank(bridge);
        token.mint(user, 100e7);

        vm.prank(user);
        token.transfer(attacker, 30e7);

        assertEq(token.balanceOf(user), 70e7);
        assertEq(token.balanceOf(attacker), 30e7);
    }

    function test_Approve_TransferFrom() public {
        vm.prank(bridge);
        token.mint(user, 100e7);

        vm.prank(user);
        token.approve(attacker, 50e7);

        vm.prank(attacker);
        token.transferFrom(user, attacker, 50e7);

        assertEq(token.balanceOf(user), 50e7);
        assertEq(token.balanceOf(attacker), 50e7);
    }

    // =============================================================
    //                       FUZZ TESTS
}
