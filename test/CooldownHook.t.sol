// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHookEvents} from "@openzeppelin/uniswap-hooks/interfaces/IHookEvents.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CooldownHook} from "../src/CooldownHook.sol";

contract CooldownHookTest is Test, Deployers, IHookEvents {
    using StateLibrary for IPoolManager;

    CooldownHook hook;
    PoolKey key0; // TOKEN = currency0, quote = currency1
    PoolKey key1; // TOKEN = currency1, quote = currency0

    uint32 constant WINDOW = 600; // 10-minute TWAP
    uint128 constant INVENTORY = 100e18;
    uint24 constant FEE = 3000; // 0.30% LP fee on both pools
    uint256 constant FEE_FACTOR = 997_000; // 1e6 - FEE
    uint256 constant ROUNDING_WEI = 2;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // Hook addresses encode permissions in their low bits: deploy the hook at an address with exactly our flags.
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        address payable hookAddr = payable(address(flags ^ (0x4444 << 144)));
        deployCodeTo(
            "CooldownHook.sol:CooldownHook", abi.encode(manager, int24(9116), uint64(1 days), address(this)), hookAddr
        );
        hook = CooldownHook(hookAddr);
        MockERC20(Currency.unwrap(currency0)).approve(hookAddr, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(hookAddr, type(uint256).max);

        // Two pools on the same hook (different tick spacing), one per TOKEN side. Both start at price 1.0.
        (key0,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(hookAddr), FEE, SQRT_PRICE_1_1);
        (key1,) = initPool(currency0, currency1, IHooks(hookAddr), FEE, int24(30), SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(key1, LIQUIDITY_PARAMS, ZERO_BYTES);

        _ready(key0, true);
        _ready(key1, false);
        // Let the oracle collect a full TWAP window of history.
        vm.warp(block.timestamp + WINDOW);
        vm.roll(block.number + 1);
    }

    // ------------------------------------------------------------------ helpers

    function _cfg(bool tokenIs0) internal pure returns (CooldownHook.PoolConfig memory) {
        return CooldownHook.PoolConfig({
            enabled: true,
            tokenIsCurrency0: tokenIs0,
            fillBps: 3000, // fill up to 30% of each buy
            maxPremiumBps: 0,
            twapWindow: WINDOW,
            blockCap: type(uint128).max,
            floorSqrtPriceX96: 0
        });
    }

    function _ready(PoolKey memory k, bool tokenIs0) internal {
        hook.increaseObservationCardinalityNext(50, k.toId());
        hook.setPoolConfig(k, _cfg(tokenIs0));
        hook.deposit(k, INVENTORY);
    }

    function _key(bool tokenIs0) internal view returns (PoolKey memory) {
        return tokenIs0 ? key0 : key1;
    }

    /// @dev Buy TOKEN: TOKEN = currency0 → oneForZero.
    function _buy(bool tokenIs0, int256 amountSpecified) internal returns (BalanceDelta) {
        return swap(_key(tokenIs0), !tokenIs0, amountSpecified, ZERO_BYTES);
    }

    function _sell(bool tokenIs0, int256 amountSpecified) internal returns (BalanceDelta) {
        return swap(_key(tokenIs0), tokenIs0, amountSpecified, ZERO_BYTES);
    }

    function _amt(BalanceDelta d, bool currency0Side) internal pure returns (int256) {
        return currency0Side ? int256(d.amount0()) : int256(d.amount1());
    }

    /// @dev Buyer's TOKEN received and quote paid (both positive).
    function _got(BalanceDelta d, bool tokenIs0) internal pure returns (uint256 tokenIn, uint256 quoteOut) {
        tokenIn = uint256(_amt(d, tokenIs0));
        quoteOut = uint256(-_amt(d, !tokenIs0));
    }

    function _inventory(PoolKey memory k) internal view returns (uint128 inv, uint128 proceeds) {
        (inv, proceeds,,) = hook.books(k.toId());
    }

    /// @dev What the insider keeps from a fill payment: the LP-fee part is donated to in-range LPs.
    function _net(uint256 pay) internal pure returns (uint256) {
        return pay - pay * FEE / 1e6;
    }

    function _setCfg(PoolKey memory k, CooldownHook.PoolConfig memory c) internal {
        hook.setPoolConfig(k, c);
    }

    /// @dev AMM amounts from the pool's Swap event (swapper signs), as (TOKEN, quote).
    function _ammAmounts(PoolKey memory k, bool tokenIs0) internal returns (int256 ammToken, int256 ammQuote) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 id = PoolId.unwrap(k.toId());
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == IPoolManager.Swap.selector) {
                if (logs[i].topics[1] != id) continue;
                (int128 a0, int128 a1,,,,) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                return tokenIs0 ? (int256(a0), int256(a1)) : (int256(a1), int256(a0));
            }
        }
        revert("no Swap event");
    }

    // ------------------------------------------------------------------ core fills (both TOKEN sides)

    function _exactInBuy(bool tokenIs0) internal {
        PoolKey memory k = _key(tokenIs0);
        uint256 x = 1e15;
        // At price 1.0: the hook fills 30% of the payment, at spot plus the 0.30% LP fee, like the AMM's first unit.
        uint256 gross = x * 3000 / 10_000;
        uint256 expectTokens = gross * FEE_FACTOR / 1e6;

        vm.recordLogs();
        BalanceDelta d = _buy(tokenIs0, -int256(x));
        (int256 ammTok, int256 ammQuote) = _ammAmounts(k, tokenIs0);
        (uint256 tokIn, uint256 quoteOut) = _got(d, tokenIs0);

        assertEq(quoteOut, x, "buyer paid exactly x");
        assertEq(ammQuote, -int256(x - gross), "AMM got only the remaining 70%");
        assertEq(tokIn, uint256(ammTok) + expectTokens, "buyer got AMM output + fill");
        (uint128 inv, uint128 proceeds) = _inventory(k);
        assertEq(inv, INVENTORY - expectTokens, "inventory down by the fill");
        assertEq(proceeds, _net(gross), "proceeds = the filled payment less the LP fee");
    }

    function test_ExactInBuy_Fills30Percent_TokenIsC0() public {
        _exactInBuy(true);
    }

    function test_ExactInBuy_Fills30Percent_TokenIsC1() public {
        _exactInBuy(false);
    }

    function _exactOutBuy(bool tokenIs0) internal {
        PoolKey memory k = _key(tokenIs0);
        uint256 y = 1e15;
        uint256 fillTokens = y * 3000 / 10_000;
        uint256 expectPay = FullMath.mulDivRoundingUp(fillTokens, 1e6, FEE_FACTOR); // price 1.0 + LP fee, rounded up

        vm.recordLogs();
        BalanceDelta d = _buy(tokenIs0, int256(y));
        (int256 ammTok, int256 ammQuote) = _ammAmounts(k, tokenIs0);
        (uint256 tokIn, uint256 quoteOut) = _got(d, tokenIs0);

        assertEq(tokIn, y, "buyer got exactly y");
        assertEq(uint256(ammTok), y - fillTokens, "AMM delivered only the remaining 70%");
        assertEq(quoteOut, uint256(-ammQuote) + expectPay, "buyer paid AMM + fill");
        (uint128 inv, uint128 proceeds) = _inventory(k);
        assertEq(inv, INVENTORY - fillTokens);
        assertEq(proceeds, _net(expectPay));
    }

    function test_ExactOutBuy_Fills30Percent_TokenIsC0() public {
        _exactOutBuy(true);
    }

    function test_ExactOutBuy_Fills30Percent_TokenIsC1() public {
        _exactOutBuy(false);
    }

    function test_Sells_NeverTouched() public {
        for (uint256 i; i < 2; i++) {
            bool tokenIs0 = i == 0;
            PoolKey memory k = _key(tokenIs0);
            vm.recordLogs();
            BalanceDelta d = _sell(tokenIs0, -1e15);
            (int256 ammTok, int256 ammQuote) = _ammAmounts(k, tokenIs0);
            assertEq(_amt(d, tokenIs0), ammTok, "seller delta == AMM delta (TOKEN)");
            assertEq(_amt(d, !tokenIs0), ammQuote, "seller delta == AMM delta (quote)");
            (uint128 inv, uint128 proceeds) = _inventory(k);
            assertEq(inv, INVENTORY);
            assertEq(proceeds, 0);
        }
    }

    function test_HookSwapEventReportsFill() public {
        uint256 gross = 3e14;
        uint256 tokens = gross * FEE_FACTOR / 1e6;
        vm.expectEmit(true, true, false, true, address(hook));
        // Hook's view: TOKEN0 out (negative), quote1 in (positive), LP-fee part in currency1.
        emit HookSwap(
            PoolId.unwrap(key0.toId()),
            address(swapRouter),
            -int128(int256(tokens)),
            int128(int256(gross)),
            0,
            uint128(gross * FEE / 1e6)
        );
        _buy(true, -1e15);
    }

    // ------------------------------------------------------------------ when the hook must NOT fill

    function test_NoFill_WhenDisabled() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.enabled = false;
        _setCfg(key0, c);
        _buy(true, -1e15);
        (uint128 inv,) = _inventory(key0);
        assertEq(inv, INVENTORY);
    }

    function test_NoFill_UnconfiguredPool() public {
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), FEE, int24(10), SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(k, LIQUIDITY_PARAMS, ZERO_BYTES);
        vm.recordLogs();
        BalanceDelta d = swap(k, false, -1e15, ZERO_BYTES);
        (, int256 ammQuote) = _ammAmounts(k, true);
        assertEq(ammQuote, -1e15, "all of the buy went to the AMM");
        assertEq(int256(d.amount1()), -1e15);
    }

    function test_NoFill_BeforeTwapWindowHasPassed() public {
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), FEE, int24(10), SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(k, LIQUIDITY_PARAMS, ZERO_BYTES);
        _ready(k, true);
        vm.warp(block.timestamp + WINDOW - 1);
        vm.roll(block.number + 1);
        swap(k, false, -1e15, ZERO_BYTES);
        (uint128 inv,) = _inventory(k);
        assertEq(inv, INVENTORY, "no fill with less than a full window of history");

        vm.warp(block.timestamp + 1);
        vm.roll(block.number + 1);
        swap(k, false, -1e15, ZERO_BYTES);
        (inv,) = _inventory(k);
        assertLt(inv, INVENTORY, "fills once the window is covered");
    }

    function test_NoFill_WhenOracleCannotHoldTheWindow() public {
        // Cardinality 1: each swap overwrites the only observation, so there is never a full window of history.
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), FEE, int24(10), SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(k, LIQUIDITY_PARAMS, ZERO_BYTES);
        hook.setPoolConfig(k, _cfg(true));
        hook.deposit(k, INVENTORY);
        for (uint256 i; i < 3; i++) {
            vm.warp(block.timestamp + WINDOW);
            vm.roll(block.number + 1);
            swap(k, false, -1e15, ZERO_BYTES);
        }
        (uint128 inv,) = _inventory(k);
        assertEq(inv, INVENTORY);
    }

    // L5: push the price down with a sell, then buy cheap. The fill doesn't happen, or happens at the TWAP.
    function _dump() internal {
        _sell(true, -2.5e15); // moves the tick down by about 50
        vm.warp(block.timestamp + 2);
        vm.roll(block.number + 1);
    }

    function test_Manipulation_SameBlock_NoCheapFill() public {
        _sell(true, -2.5e15);
        (, int24 tick,,) = manager.getSlot0(key0.toId());
        assertLt(tick, -40, "price pushed down");
        _buy(true, -1e15);
        (uint128 inv,) = _inventory(key0);
        assertEq(inv, INVENTORY, "no fill below TWAP");
    }

    function test_Manipulation_NextBlock_NoCheapFill() public {
        _dump();
        _buy(true, -1e15);
        (uint128 inv,) = _inventory(key0);
        assertEq(inv, INVENTORY, "no fill below TWAP");
    }

    function test_Manipulation_WithPremium_FillsAtTwapNotSpot() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.maxPremiumBps = 100; // buyers accept up to 1% above spot
        _setCfg(key0, c);
        _dump();

        (uint160 spot, int24 tick,,) = manager.getSlot0(key0.toId());
        (int24 avgTick, bool ok) = hook.twapTick(key0, WINDOW);
        assertTrue(ok);
        assertGt(avgTick, tick, "TWAP above the manipulated spot");
        (uint160 fillPrice, bool fillOk) = hook.fillSqrtPrice(key0);
        assertTrue(fillOk);
        assertEq(fillPrice, TickMath.getSqrtPriceAtTick(avgTick), "fill at TWAP");
        assertGt(fillPrice, spot);

        _buy(true, -1e15);
        (uint128 inv, uint128 proceeds) = _inventory(key0);
        uint256 sold = INVENTORY - inv;
        assertGt(sold, 0);
        // Net of the LP fee, the insider got at least the TWAP price per TOKEN (price = sqrt² / 2^192).
        uint256 netQuote = proceeds; // already net of the LP fee, which went to LPs
        uint256 atTwap = FullMath.mulDiv(sold, uint256(fillPrice) * fillPrice, 1 << 192);
        assertGe(netQuote + 1, atTwap, "insider paid at least TWAP");
        uint256 atSpot = FullMath.mulDiv(sold, uint256(spot) * spot, 1 << 192);
        assertGt(netQuote, atSpot, "insider paid more than the manipulated spot");
    }

    function test_Floor_BlocksFillsBelowIt() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(100); // ~1% above the current price
        _setCfg(key0, c);
        _buy(true, -1e15);
        (uint128 inv,) = _inventory(key0);
        assertEq(inv, INVENTORY, "spot below floor: no fill");

        c.maxPremiumBps = 200; // buyer tolerates 2%: fill at the floor
        _setCfg(key0, c);
        (uint160 p, bool ok) = hook.fillSqrtPrice(key0);
        assertTrue(ok);
        assertEq(p, c.floorSqrtPriceX96);
        _buy(true, -1e15);
        (inv,) = _inventory(key0);
        assertLt(inv, INVENTORY);
    }

    function test_Floor_TokenIsC1() public {
        // TOKEN = currency1: a higher TOKEN price is a LOWER pool sqrtPrice.
        CooldownHook.PoolConfig memory c = _cfg(false);
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(-100);
        _setCfg(key1, c);
        _buy(false, -1e15);
        (uint128 inv,) = _inventory(key1);
        assertEq(inv, INVENTORY, "spot below floor: no fill");
        c.maxPremiumBps = 200;
        _setCfg(key1, c);
        _buy(false, -1e15);
        (inv,) = _inventory(key1);
        assertLt(inv, INVENTORY);
    }

    function test_RespectsBuyerPriceLimit() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(100);
        c.maxPremiumBps = 200;
        _setCfg(key0, c);
        // The buyer allows the price to rise only to tick 50: a fill at tick 100 is outside their limit.
        swapRouter.swap(
            key0,
            SwapParams({zeroForOne: false, amountSpecified: -1e15, sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(50)}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        (uint128 inv,) = _inventory(key0);
        assertEq(inv, INVENTORY);
    }

    // ------------------------------------------------------------------ caps

    function test_BlockCap() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.blockCap = 1e14;
        _setCfg(key0, c);

        _buy(true, -1e15); // would fill 2.991e14, capped at 1e14
        (uint128 inv, uint128 proceeds) = _inventory(key0);
        assertEq(INVENTORY - inv, 1e14, "capped");
        assertEq(proceeds, _net(FullMath.mulDivRoundingUp(1e14, 1e6, FEE_FACTOR)), "pay for exactly the capped amount");

        _buy(true, -1e15); // same block: cap used up
        (uint128 inv2,) = _inventory(key0);
        assertEq(inv2, inv, "no more fills this block");

        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 2);
        _buy(true, -1e15);
        (uint128 inv3,) = _inventory(key0);
        assertEq(inv2 - inv3, 1e14, "cap resets next block");
    }

    function test_InventoryCap_ExactOut() public {
        hook.withdrawInventory(key0, address(this), INVENTORY - 5e13);
        BalanceDelta d = _buy(true, 1e15);
        (uint256 tokIn,) = _got(d, true);
        assertEq(tokIn, 1e15, "buyer still gets exactly y");
        (uint128 inv, uint128 proceeds) = _inventory(key0);
        assertEq(inv, 0, "inventory used up");
        assertEq(proceeds, _net(FullMath.mulDivRoundingUp(5e13, 1e6, FEE_FACTOR)));
    }

    // ------------------------------------------------------------------ buyer is never worse off (fuzz)

    function testFuzz_BuyerNeverWorseOff_ExactIn(uint256 x, uint16 fillBps, bool tokenIs0) public {
        x = bound(x, 1e3, 5e15); // stays inside the liquidity range
        fillBps = uint16(bound(fillBps, 0, 10_000));
        PoolKey memory k = _key(tokenIs0);
        CooldownHook.PoolConfig memory c = _cfg(tokenIs0);
        c.fillBps = fillBps;
        _setCfg(k, c);

        uint256 snap = vm.snapshotState();
        (uint256 withHook, uint256 paidWith) = _got(_buy(tokenIs0, -int256(x)), tokenIs0);
        vm.revertToState(snap);
        c.enabled = false;
        _setCfg(k, c);
        (uint256 without, uint256 paidWithout) = _got(_buy(tokenIs0, -int256(x)), tokenIs0);

        assertEq(paidWith, paidWithout, "same payment");
        // Splitting one buy into fill + AMM rounds twice, so the buyer can lose a wei or two when the price-impact
        // saving is smaller than that (small buys, deep pools).
        assertGe(withHook + ROUNDING_WEI, without, "at least as many tokens with the hook (rounding aside)");
    }

    function testFuzz_BuyerNeverWorseOff_ExactOut(uint256 y, uint16 fillBps, bool tokenIs0) public {
        y = bound(y, 1e3, 5e15);
        fillBps = uint16(bound(fillBps, 0, 10_000));
        PoolKey memory k = _key(tokenIs0);
        CooldownHook.PoolConfig memory c = _cfg(tokenIs0);
        c.fillBps = fillBps;
        _setCfg(k, c);

        uint256 snap = vm.snapshotState();
        (uint256 gotWith, uint256 payWith) = _got(_buy(tokenIs0, int256(y)), tokenIs0);
        vm.revertToState(snap);
        c.enabled = false;
        _setCfg(k, c);
        (uint256 gotWithout, uint256 payWithout) = _got(_buy(tokenIs0, int256(y)), tokenIs0);

        assertEq(gotWith, gotWithout, "same tokens");
        assertLe(payWith, payWithout + ROUNDING_WEI, "pays no more with the hook (rounding aside)");
    }

    function test_BigBuy_BuyerGetsMoreTokens() public {
        // A buy that moves the price: the 30% filled at the first-unit price saves the buyer real price impact.
        uint256 snap = vm.snapshotState();
        (uint256 withHook,) = _got(_buy(true, -5e15), true);
        vm.revertToState(snap);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.enabled = false;
        _setCfg(key0, c);
        (uint256 without,) = _got(_buy(true, -5e15), true);
        emit log_named_uint("tokens with hook   ", withHook);
        emit log_named_uint("tokens without hook", without);
        assertGt(withHook, without + without / 1000, "more than 0.1% more tokens");
    }

    // ------------------------------------------------------------------ organic buy volume (basis for volume caps)

    function test_OrganicVolume_CountsOnlyTheAmmPart() public {
        uint64 e = hook.epochOf(block.timestamp);
        vm.recordLogs();
        BalanceDelta d = _buy(true, -1e15); // 30% filled from inventory, 70% through the AMM
        (int256 ammTok,) = _ammAmounts(key0, true);
        (uint256 tokIn,) = _got(d, true);
        assertEq(hook.organicBuyVolume(key0.toId(), e), uint256(ammTok), "AMM part only");
        assertLt(uint256(ammTok), tokIn, "the fill is excluded");

        _sell(true, -1e15); // sells don't count
        assertEq(hook.organicBuyVolume(key0.toId(), e), uint256(ammTok));

        vm.warp(block.timestamp + 1 days);
        vm.roll(block.number + 1);
        _buy(true, -1e15);
        assertEq(hook.organicBuyVolume(key0.toId(), e), uint256(ammTok), "old epoch closed");
        assertGt(hook.organicBuyVolume(key0.toId(), e + 1), 0, "new epoch counting");
    }

    function test_OrganicVolume_FullFillCountsZero() public {
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = 10_000;
        _setCfg(key0, c);
        _buy(true, -1e15);
        assertEq(hook.organicBuyVolume(key0.toId(), hook.epochOf(block.timestamp)), 0);
    }

    // ------------------------------------------------------------------ native ETH as the quote currency

    function test_NativeQuote_FillAndWithdraw() public {
        (PoolKey memory k,) = initPoolAndAddLiquidityETH(
            CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), FEE, SQRT_PRICE_1_1, 1 ether
        );
        _ready(k, false); // TOKEN = currency1, paid for in ETH
        vm.warp(block.timestamp + WINDOW);
        vm.roll(block.number + 1);

        swap(k, true, -1e15, ZERO_BYTES); // buy TOKEN1 with 0.001 ETH
        (uint128 inv, uint128 proceeds) = _inventory(k);
        assertEq(proceeds, _net(3e14));
        assertEq(INVENTORY - inv, uint256(3e14) * FEE_FACTOR / 1e6);

        address payable to = payable(makeAddr("insider"));
        hook.withdrawProceeds(k, to, proceeds);
        assertEq(to.balance, _net(3e14), "ETH proceeds paid out");
    }

    function test_HookRejectsPlainEth() public {
        (bool s,) = address(hook).call{value: 1}("");
        assertFalse(s, "proceeds are held as claims, so the hook never needs to receive ETH");
    }

    function test_UnlockCallback_OnlyFromPoolManager() public {
        vm.expectRevert();
        hook.unlockCallback(abi.encode(currency1, address(this), uint256(1)));
    }

    // ------------------------------------------------------------------ owner functions

    function test_WithdrawProceedsAndInventory() public {
        _buy(true, -1e15);
        (uint128 inv, uint128 proceeds) = _inventory(key0);
        address to = makeAddr("insider");
        hook.withdrawProceeds(key0, to, proceeds);
        hook.withdrawInventory(key0, to, inv);
        assertEq(currency1.balanceOf(to), proceeds);
        assertEq(currency0.balanceOf(to), inv);
        vm.expectRevert(CooldownHook.InsufficientBalance.selector);
        hook.withdrawInventory(key0, to, 1);
    }

    function test_OnlyOwner() public {
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger);
        vm.expectRevert(err);
        hook.setPoolConfig(key0, _cfg(true));
        vm.expectRevert(err);
        hook.deposit(key0, 1);
        vm.expectRevert(err);
        hook.withdrawInventory(key0, stranger, 1);
        vm.expectRevert(err);
        hook.withdrawProceeds(key0, stranger, 1);
        vm.stopPrank();
    }

    function test_ConfigChecks() public {
        CooldownHook.PoolConfig memory c = _cfg(true);

        PoolKey memory other = key0;
        other.hooks = IHooks(address(0));
        vm.expectRevert(CooldownHook.NotThisHook.selector);
        hook.setPoolConfig(other, c);

        PoolKey memory uninit = key0;
        uninit.tickSpacing = 7;
        vm.expectRevert(CooldownHook.PoolNotInitializedYet.selector);
        hook.setPoolConfig(uninit, c);

        c.fillBps = 10_001;
        vm.expectRevert(CooldownHook.BadConfig.selector);
        hook.setPoolConfig(key0, c);

        c = _cfg(false); // flipping the TOKEN side while inventory is held
        vm.expectRevert(CooldownHook.SideLocked.selector);
        hook.setPoolConfig(key0, c);
    }
}
