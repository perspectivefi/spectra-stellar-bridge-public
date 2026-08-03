// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.23;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title MockPrincipalToken
 * @notice Mock Principal Token for testing
 */
contract MockPrincipalToken is ERC20 {
    uint256 private _maturity;
    address private _underlying;
    uint8 private _decimals;

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        uint256 maturity_,
        address underlying_
    ) ERC20(name_, symbol_) {
        _decimals = decimals_;
        _maturity = maturity_;
        _underlying = underlying_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function maturity() external view returns (uint256) {
        return _maturity;
    }

    function underlying() external view returns (address) {
        return _underlying;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}
