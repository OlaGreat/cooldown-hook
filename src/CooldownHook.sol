// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Built on OpenZeppelin uniswap-hooks (MIT) — https://github.com/OpenZeppelin/uniswap-hooks
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title CooldownHook
/// @notice Insider token unlocks sold only into incoming buys, under public, pre-committed plans
///         (inspired by Rule 144 volume limits and Rule 10b5-1 trading plans).
/// @dev SKELETON (day 1): declares the permissions the final design needs and counts buys/sells.
///      Partial fills (beforeSwapReturnDelta), plans, caps and the TWAP floor come next — see docs/COOLDOWN.md.
contract CooldownHook is BaseHook {
    /// @notice Number of swaps seen per direction (placeholder bookkeeping for day 1 tests).
    uint256 public buys;
    uint256 public sells;

    /// @notice Pool's TOKEN side: true if TOKEN is currency0. Set per pool in the full version.
    bool public immutable tokenIsCurrency0;

    constructor(IPoolManager _poolManager, bool _tokenIsCurrency0) BaseHook(_poolManager) {
        tokenIsCurrency0 = _tokenIsCurrency0;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true, // record pool + start TWAP
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true, // fill part of buys from insider inventory
            afterSwap: true, // volume + TWAP bookkeeping
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true, // partial fill
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(address, PoolKey calldata, uint160, int24) internal pure override returns (bytes4) {
        return this.afterInitialize.selector;
    }

    /// @dev A "buy" = TOKEN leaves the pool. If TOKEN is currency0, a buy is oneForZero (zeroForOne == false).
    function _isBuy(SwapParams calldata params) internal view returns (bool) {
        return tokenIsCurrency0 ? !params.zeroForOne : params.zeroForOne;
    }

    function _beforeSwap(address, PoolKey calldata, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (_isBuy(params)) buys++;
        else sells++;
        // Day 1: no fill yet — the whole swap goes to the AMM.
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        pure
        override
        returns (bytes4, int128)
    {
        return (this.afterSwap.selector, 0);
    }
}
