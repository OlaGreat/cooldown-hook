// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CooldownFixture} from "./utils/CooldownFixture.sol";

/// @notice Swap gas on the same liquidity: a pool without a hook, a Cooldown pool with no plan inventory, a Cooldown
///         pool where 30% of the buy is filled from plans, and a sell on a Cooldown pool. Each test measures one swap,
///         in its own transaction, so storage is cold the way it is for a real swap. Numbers include PoolSwapTest's
///         own overhead (settling and taking the tokens), which is the same in every case.
contract CooldownHookGasTest is CooldownFixture {
    PoolKey plain;
    PoolKey cooled; // inventory deposited: buys are partly filled
    PoolKey empty; // same hook, no inventory: buys go fully to the AMM

    int256 constant BUY = -1e18; // exact-in: pay 1 quote unit

    function setUp() public {
        _setUpManagerAndHook();
        (plain,) = initPool(currency0, currency1, IHooks(address(0)), 3000, int24(60), SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            plain, ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 1e21, salt: 0}), ZERO_BYTES
        );
        cooled = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e21, true);
        empty = _pool(3000, 30, SQRT_PRICE_1_1, -120, 120, 1e21, true);
        hook.deposit(cooled, 100e18);
        _age();
    }

    function _gas(PoolKey memory k, bool buy) internal returns (uint256 used) {
        uint256 g = gasleft();
        if (buy) _buyK(k, true, BUY);
        else _swap(k, true, BUY, MIN_PRICE_LIMIT);
        used = g - gasleft();
    }

    function test_Gas_Buy_NoHook() public {
        console2.log("buy, pool without hook:", _gas(plain, true));
    }

    function test_Gas_Buy_CooldownNoFill() public {
        uint256 used = _gas(empty, true);
        (uint128 inv,) = _book(empty);
        assertEq(inv, 0, "no inventory, no fill");
        console2.log("buy, Cooldown pool, no fill:", used);
    }

    function test_Gas_Buy_CooldownWithFill() public {
        uint256 used = _gas(cooled, true);
        (uint128 inv,) = _book(cooled);
        assertLt(inv, 100e18, "part of the buy was filled");
        console2.log("buy, Cooldown pool, 30% filled:", used);
    }

    function test_Gas_Sell_Cooldown() public {
        console2.log("sell, Cooldown pool:", _gas(cooled, false));
    }
}
