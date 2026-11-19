// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {CooldownHook} from "../src/CooldownHook.sol";

contract CooldownHookTest is Test, Deployers {
    CooldownHook hook;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // Hook addresses encode permissions in their low bits: deploy the hook at an address with exactly our flags.
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        address hookAddr = address(flags ^ (0x4444 << 144));
        // TOKEN = currency0 for this test
        deployCodeTo("CooldownHook.sol:CooldownHook", abi.encode(manager, true), hookAddr);
        hook = CooldownHook(hookAddr);

        (key,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(hookAddr), 3000, SQRT_PRICE_1_1);
    }

    function test_PoolWorksWithHook() public view {
        assertEq(address(key.hooks), address(hook));
    }

    function test_BuyAndSellAreClassified() public {
        // TOKEN is currency0: buying TOKEN = paying currency1 = oneForZero
        swap(key, false, -1e15, ZERO_BYTES); // buy, exact input 0.001 currency1
        swap(key, true, -1e15, ZERO_BYTES); // sell, exact input 0.001 TOKEN
        assertEq(hook.buys(), 1);
        assertEq(hook.sells(), 1);
    }

    function test_NoFillYet_SwapIsFullyAMM() public {
        uint256 bal0Before = currency0.balanceOfSelf();
        BalanceDelta delta = swap(key, false, -1e15, ZERO_BYTES);
        assertEq(int256(delta.amount1()), -1e15, "full input reached AMM");
        assertGt(currency0.balanceOfSelf(), bal0Before, "buyer received TOKEN");
    }
}
