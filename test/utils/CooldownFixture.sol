// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CooldownHook} from "../../src/CooldownHook.sol";

/// @dev Shared setup for the newer test suites: a CooldownHook at a flagged address, owned by the test contract,
///      plus helpers to make pools and trade.
abstract contract CooldownFixture is Test, Deployers {
    using StateLibrary for IPoolManager;

    CooldownHook hook;
    uint32 constant WINDOW = 600;
    uint64 constant EPOCH = 1 days;

    uint160 constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function _deployHook(string memory artifact, uint16 salt, uint64 epochLength) internal returns (address payable a) {
        a = payable(address(FLAGS ^ (uint160(salt) << 144)));
        deployCodeTo(artifact, abi.encode(manager, int24(9116), epochLength, address(this)), a);
    }

    function _setUpManagerAndHook() internal {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        hook = CooldownHook(_deployHook("CooldownHook.sol:CooldownHook", 0x4444, EPOCH));
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
    }

    function _cfg(bool tokenIs0) internal pure returns (CooldownHook.PoolConfig memory) {
        return CooldownHook.PoolConfig({
            enabled: true,
            tokenIsCurrency0: tokenIs0,
            fillBps: 3000,
            maxPremiumBps: 0,
            twapWindow: WINDOW,
            blockCap: type(uint128).max,
            floorSqrtPriceX96: 0
        });
    }

    /// @dev Pool on `hook` with one liquidity position, oracle grown, config set and inventory deposited.
    function _pool(uint24 fee, int24 spacing, uint160 sqrtPrice, int24 lo, int24 hi, int256 liq, bool tokenIs0)
        internal
        returns (PoolKey memory k)
    {
        (k,) = initPool(currency0, currency1, IHooks(address(hook)), fee, spacing, sqrtPrice);
        if (liq != 0) {
            modifyLiquidityRouter.modifyLiquidity(
                k, ModifyLiquidityParams({tickLower: lo, tickUpper: hi, liquidityDelta: liq, salt: 0}), ZERO_BYTES
            );
        }
        hook.increaseObservationCardinalityNext(20, k.toId());
        hook.setPoolConfig(k, _cfg(tokenIs0));
    }

    function _age() internal {
        vm.warp(block.timestamp + WINDOW);
        vm.roll(block.number + 1);
    }

    function _swap(PoolKey memory k, bool zeroForOne, int256 amount, uint160 limit) internal returns (BalanceDelta) {
        return swapRouter.swap(
            k,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /// @dev Buy TOKEN with no price limit (TOKEN = currency0 → oneForZero).
    function _buyK(PoolKey memory k, bool tokenIs0, int256 amount) internal returns (BalanceDelta) {
        return _swap(k, !tokenIs0, amount, tokenIs0 ? MAX_PRICE_LIMIT : MIN_PRICE_LIMIT);
    }

    function _book(PoolKey memory k) internal view returns (uint128 inv, uint128 proceeds) {
        (inv, proceeds,,) = hook.books(k.toId());
    }

    function _amt(BalanceDelta d, bool currency0Side) internal pure returns (int256) {
        return currency0Side ? int256(d.amount0()) : int256(d.amount1());
    }
}

/// @dev ERC20 that burns 1% of every transferFrom (a fee-on-transfer token).
contract FeeOnTransferToken is MockERC20 {
    constructor() MockERC20("Fee", "FEE", 18) {}

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 fee = amount / 100;
        _burn(from, fee);
        return super.transferFrom(from, to, amount - fee);
    }
}
