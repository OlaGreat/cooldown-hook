// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {CooldownFixture, FeeOnTransferToken} from "./utils/CooldownFixture.sol";

/// @notice Edge cases and inputs for the hook: other prices and fees, boundaries of every cap and limit, reverts.
contract CooldownEdgeTest is CooldownFixture {
    using StateLibrary for IPoolManager;

    uint128 constant INV = 100e18;

    function setUp() public {
        _setUpManagerAndHook();
    }

    function _ready(PoolKey memory k, uint128 inv) internal {
        hook.deposit(k, inv);
        _age();
    }

    function _std(bool tokenIs0) internal returns (PoolKey memory k) {
        k = _pool(3000, tokenIs0 ? int24(60) : int24(30), SQRT_PRICE_1_1, -120, 120, 1e18, tokenIs0);
        _ready(k, INV);
    }

    function _setFill(PoolKey memory k, bool tokenIs0, uint16 bps) internal {
        CooldownHook.PoolConfig memory c = _cfg(tokenIs0);
        c.fillBps = bps;
        hook.setPoolConfig(k, c);
    }

    // ------------------------------------------------------------------ other prices (exact numbers)

    function test_PriceFour_TokenIsC0() public {
        // sqrtPrice 2 → 4 currency1 per TOKEN0.
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_4_1, 13200, 14520, 1e18, true);
        _ready(k, INV);
        _buyK(k, true, -1e15);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(INV - inv, uint256(3e14) * 997_000 / 1e6 / 4, "a quarter TOKEN per quote, less the fee");
        assertEq(proceeds, 3e14 - 3e14 * 3000 / 1e6);
    }

    function test_PriceQuarter_TokenIsC1() public {
        // sqrtPrice 1/2 → 0.25 currency1 per currency0, so 0.25 TOKEN1 per quote0.
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_4, -14520, -13200, 1e18, false);
        _ready(k, INV);
        _buyK(k, false, -1e15);
        (uint128 inv,) = _book(k);
        assertEq(INV - inv, uint256(3e14) * 997_000 / 1e6 / 4);
    }

    function test_PriceFour_ExactOut_TokenIsC0() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_4_1, 13200, 14520, 1e18, true);
        _ready(k, INV);
        _buyK(k, true, 1e15); // receive exactly 1e15 TOKEN0
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(INV - inv, 3e14);
        uint256 pay = FullMath.mulDivRoundingUp(3e14 * 4, 1e6, 997_000);
        assertEq(proceeds, pay - pay * 3000 / 1e6);
    }

    // ------------------------------------------------------------------ extreme prices (sqrtPrice above 2^128)

    function _extreme(int24 tick, bool tokenIs0, uint128 inv) internal returns (PoolKey memory k) {
        int24 lo = (tick / 60 - 7) * 60;
        int24 hi = (tick / 60 + 7) * 60;
        k = _pool(3000, 60, TickMath.getSqrtPriceAtTick(tick), lo, hi, 1e18, tokenIs0);
        _ready(k, inv);
    }

    function test_ExtremeHighPrice_TokenIsC0() public {
        PoolKey memory k = _extreme(500_000, true, INV); // TOKEN0 worth ~5e21 currency1
        (uint160 s,,,) = manager.getSlot0(k.toId());
        assertGt(s, type(uint128).max, "exercises the 2^64-scaled price path");
        int256 x = -1e30;
        _buyK(k, true, x);
        (uint128 inv,) = _book(k);
        uint256 net = 3e29 * 997_000 / 1e6;
        uint256 approx = FullMath.mulDiv(FullMath.mulDiv(net, 1 << 96, s), 1 << 96, s);
        assertApproxEqAbs(INV - inv, approx, 1);
        assertGt(INV - inv, 0);
    }

    function test_ExtremeHighPrice_TokenIsC1() public {
        PoolKey memory k = _extreme(500_000, false, type(uint128).max / 2); // TOKEN1 almost free
        (uint160 s,,,) = manager.getSlot0(k.toId());
        _buyK(k, false, -1e6);
        (uint128 inv,) = _book(k);
        uint256 net = 3e5 * 997_000 / 1e6;
        uint256 approx = FullMath.mulDiv(FullMath.mulDiv(net, s, 1 << 96), s, 1 << 96);
        assertApproxEqRel(type(uint128).max / 2 - inv, approx, 1e9);
    }

    function test_ExtremeLowPrice_BothSides() public {
        PoolKey memory a = _extreme(-500_000, true, type(uint128).max / 2); // TOKEN0 almost free
        _buyK(a, true, -1e6);
        (uint128 invA,) = _book(a);
        assertLt(invA, type(uint128).max / 2);

        PoolKey memory b = _pool(3000, 30, TickMath.getSqrtPriceAtTick(-500_010), -500_220, -499_800, 1e18, false);
        _ready(b, INV); // TOKEN1 very dear
        _buyK(b, false, -1e30);
        (uint128 invB,) = _book(b);
        assertLt(invB, INV);
    }

    // ------------------------------------------------------------------ regression: payment larger than the PoolManager holds

    function test_FillPaymentLargerThanPoolManagerBalance() public {
        // Thin pool: the PoolManager holds far less currency1 than the buy pays. Mid-swap the buyer hasn't paid yet,
        // so the hook must take its payment as claims, not tokens (a token transfer here used to revert).
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e12, true);
        _ready(k, 1e30);
        _setFill(k, true, 10_000);
        uint256 x = 1e21;
        assertLt(currency1.balanceOf(address(manager)), x, "PoolManager holds less than the payment");
        _buyK(k, true, -int256(x));
        (, uint128 proceeds) = _book(k);
        assertEq(proceeds, x - x * 3000 / 1e6, "full fill, less the LP fee donated to the thin pool's LPs");
        address to = makeAddr("insider");
        hook.withdrawProceeds(k, to, proceeds);
        assertEq(currency1.balanceOf(to), proceeds, "withdrawn once the buyer has paid");
    }

    // ------------------------------------------------------------------ fill share and caps at their limits

    function test_FillBpsZero_NoFill() public {
        PoolKey memory k = _std(true);
        _setFill(k, true, 0);
        _buyK(k, true, -1e15);
        (uint128 inv,) = _book(k);
        assertEq(inv, INV);
    }

    function test_FillBpsFull_ExactOut_AmmUntouched() public {
        PoolKey memory k = _std(true);
        _setFill(k, true, 10_000);
        (uint160 before,,,) = manager.getSlot0(k.toId());
        BalanceDelta d = _buyK(k, true, 1e15);
        (uint160 after_,,,) = manager.getSlot0(k.toId());
        assertEq(after_, before, "price unchanged: the AMM wasn't used");
        assertEq(_amt(d, true), 1e15);
        (uint128 inv,) = _book(k);
        assertEq(INV - inv, 1e15);
    }

    function test_InventoryExactlyTheFill() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        uint128 exact = uint128(uint256(3e14) * 997_000 / 1e6);
        _ready(k, exact);
        _buyK(k, true, -1e15);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(inv, 0);
        assertEq(proceeds, 3e14 - 3e14 * 3000 / 1e6, "uncapped path: pays the full share");
    }

    function test_InventoryOneWeiShort_CappedPath() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        uint128 short = uint128(uint256(3e14) * 997_000 / 1e6) - 1;
        _ready(k, short);
        _buyK(k, true, -1e15);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(inv, 0);
        uint256 pay = FullMath.mulDivRoundingUp(short, 1e6, 997_000);
        assertEq(proceeds, pay - pay * 3000 / 1e6, "capped path: pays for exactly what was sold");
    }

    function test_EmptyInventory_NoFill() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        _age();
        BalanceDelta d = _buyK(k, true, -1e15);
        assertEq(_amt(d, false), -1e15);
        (, uint128 proceeds) = _book(k);
        assertEq(proceeds, 0);
    }

    function test_BlockCapZero_NoFill() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.blockCap = 0;
        hook.setPoolConfig(k, c);
        _buyK(k, true, -1e15);
        (uint128 inv,) = _book(k);
        assertEq(inv, INV);
    }

    function test_BlockCap_ExactlyUsedUpByOneBuy() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.blockCap = uint128(uint256(3e14) * 997_000 / 1e6);
        hook.setPoolConfig(k, c);
        _buyK(k, true, -1e15);
        _buyK(k, true, -1e15); // same block
        (uint128 inv,) = _book(k);
        assertEq(INV - inv, c.blockCap);
    }

    function test_TwoBuysSameBlock_BothFill() public {
        PoolKey memory k = _std(true);
        _buyK(k, true, -1e15);
        (uint128 inv1,) = _book(k);
        _buyK(k, true, -1e15);
        (uint128 inv2,) = _book(k);
        assertLt(inv2, inv1, "the second buy in the block is filled too");
    }

    // ------------------------------------------------------------------ premium and buyer limit at their boundaries

    function test_MaxPremium_Boundary() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.maxPremiumBps = 100; // 1%
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(99); // 1.0001^99 = 0.995% above spot
        hook.setPoolConfig(k, c);
        (, bool ok) = hook.fillSqrtPrice(k);
        assertTrue(ok, "just under the premium: fill");
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(101); // 1.015% above spot
        hook.setPoolConfig(k, c);
        (, ok) = hook.fillSqrtPrice(k);
        assertFalse(ok, "just over the premium: no fill");
    }

    function test_BuyerLimitEqualToFillPrice_Fills() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.maxPremiumBps = 200;
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(100);
        hook.setPoolConfig(k, c);
        _swap(k, false, -1e15, c.floorSqrtPriceX96); // the buyer accepts exactly the fill price
        (uint128 inv,) = _book(k);
        assertLt(inv, INV);
    }

    function test_BuyerLimit_TokenIsC1() public {
        PoolKey memory k = _std(false);
        CooldownHook.PoolConfig memory c = _cfg(false);
        c.maxPremiumBps = 200;
        c.floorSqrtPriceX96 = TickMath.getSqrtPriceAtTick(-100); // TOKEN1 priced 1% above spot
        hook.setPoolConfig(k, c);
        _swap(k, true, -1e15, TickMath.getSqrtPriceAtTick(-50)); // buyer stops at a 0.5% move
        (uint128 inv,) = _book(k);
        assertEq(inv, INV, "fill price outside the buyer's limit: no fill");
        _swap(k, true, -1e15, TickMath.getSqrtPriceAtTick(-150));
        (inv,) = _book(k);
        assertLt(inv, INV, "within the limit: fill");
    }

    function test_Manipulation_TokenIsC1_NoCheapFill() public {
        PoolKey memory k = _std(false);
        // Sell TOKEN1 (oneForZero) to make it cheaper, then buy it back.
        _swap(k, false, -2.5e15, MAX_PRICE_LIMIT);
        (, int24 tick,,) = manager.getSlot0(k.toId());
        assertGt(tick, 40, "TOKEN1 pushed cheaper");
        _buyK(k, false, -1e15);
        (uint128 inv,) = _book(k);
        assertEq(inv, INV);
    }

    // ------------------------------------------------------------------ sells of every kind are untouched

    function test_SellExactOut_Untouched() public {
        PoolKey memory k = _std(true);
        _swap(k, true, 1e15, MIN_PRICE_LIMIT); // sell TOKEN0 for exactly 1e15 currency1
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(inv, INV);
        assertEq(proceeds, 0);
    }

    function testFuzz_SellsNeverTouchInventory(uint256 amt, bool exactIn, bool tokenIs0) public {
        PoolKey memory k = _std(tokenIs0);
        amt = bound(amt, 1, 5e15);
        _swap(k, tokenIs0, exactIn ? -int256(amt) : int256(amt), tokenIs0 ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(inv, INV);
        assertEq(proceeds, 0);
    }

    // ------------------------------------------------------------------ native ETH quote, exact output

    function test_NativeQuote_ExactOut() public {
        (PoolKey memory k,) =
            initPool(CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity{value: 1 ether}(k, LIQUIDITY_PARAMS, ZERO_BYTES);
        hook.increaseObservationCardinalityNext(20, k.toId());
        hook.setPoolConfig(k, _cfg(false));
        _ready(k, INV);
        BalanceDelta d = swapRouter.swap{value: 1e16}(
            k,
            SwapParams({zeroForOne: true, amountSpecified: 1e15, sqrtPriceLimitX96: MIN_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        assertEq(_amt(d, false), 1e15, "got exactly 1e15 TOKEN1");
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(INV - inv, 3e14);
        assertEq(manager.balanceOf(address(hook), 0), proceeds, "ETH proceeds held as claims");
    }

    // ------------------------------------------------------------------ config and deposit reverts

    function test_Config_TwapWindowZero_Reverts() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.twapWindow = 0;
        vm.expectRevert(CooldownHook.BadConfig.selector);
        hook.setPoolConfig(k, c);
    }

    function test_Config_NativeTokenSide_Reverts() public {
        (PoolKey memory k,) =
            initPool(CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        vm.expectRevert(CooldownHook.TokenMustBeERC20.selector);
        hook.setPoolConfig(k, _cfg(true)); // TOKEN would be ETH
    }

    function test_Config_SameSideCanChangeWithInventory() public {
        PoolKey memory k = _std(true);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = 1234;
        hook.setPoolConfig(k, c);
        (,, uint16 fillBps,,,,) = hook.configs(k.toId());
        assertEq(fillBps, 1234);
    }

    function test_Config_SideCanChangeWhenEmpty() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        hook.setPoolConfig(k, _cfg(false));
        (, bool t0,,,,,) = hook.configs(k.toId());
        assertFalse(t0);
    }

    function test_Deposit_Unconfigured_Reverts() public {
        (PoolKey memory k,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, int24(10), SQRT_PRICE_1_1);
        vm.expectRevert(CooldownHook.BadConfig.selector);
        hook.deposit(k, 1);
    }

    function test_Deposit_FeeOnTransferToken_Reverts() public {
        FeeOnTransferToken fee = new FeeOnTransferToken();
        MockERC20 other = new MockERC20("Q", "Q", 18);
        fee.mint(address(this), 1e24);
        fee.approve(address(hook), type(uint256).max);
        (Currency c0, Currency c1) = address(fee) < address(other)
            ? (Currency.wrap(address(fee)), Currency.wrap(address(other)))
            : (Currency.wrap(address(other)), Currency.wrap(address(fee)));
        (PoolKey memory k,) = initPool(c0, c1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        hook.setPoolConfig(k, _cfg(address(fee) < address(other)));
        vm.expectRevert(CooldownHook.FeeOnTransferToken.selector);
        hook.deposit(k, 1e18);
    }

    function test_Deposit_Zero_IsANoOp() public {
        PoolKey memory k = _std(true);
        hook.deposit(k, 0);
        (uint128 inv,) = _book(k);
        assertEq(inv, INV);
    }

    function test_WithdrawProceeds_MoreThanEarned_Reverts() public {
        PoolKey memory k = _std(true);
        _buyK(k, true, -1e15);
        (, uint128 proceeds) = _book(k);
        vm.expectRevert(CooldownHook.InsufficientBalance.selector);
        hook.withdrawProceeds(k, address(this), proceeds + 1);
    }

    // ------------------------------------------------------------------ views and wiring

    function test_Permissions_MatchTheAddress() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.afterInitialize && p.beforeSwap && p.afterSwap && p.beforeSwapReturnDelta);
        assertFalse(p.beforeInitialize || p.beforeAddLiquidity || p.afterAddLiquidity || p.beforeRemoveLiquidity);
        assertFalse(p.afterRemoveLiquidity || p.beforeDonate || p.afterDonate || p.afterSwapReturnDelta);
        assertFalse(p.afterAddLiquidityReturnDelta || p.afterRemoveLiquidityReturnDelta);
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, FLAGS);
    }

    function test_EpochOf() public view {
        assertEq(hook.epochOf(0), 0);
        assertEq(hook.epochOf(EPOCH - 1), 0);
        assertEq(hook.epochOf(EPOCH), 1);
        assertEq(hook.epochOf(10 * EPOCH + 5), 10);
    }

    function test_Views_WhenDisabledOrNoHistory() public {
        PoolKey memory k = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        (, bool ok) = hook.fillSqrtPrice(k);
        assertFalse(ok, "no TWAP history yet");
        (, bool hasTwap) = hook.twapTick(k, WINDOW);
        assertFalse(hasTwap);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.enabled = false;
        hook.setPoolConfig(k, c);
        _age();
        (uint160 p, bool ok2) = hook.fillSqrtPrice(k);
        assertEq(p, 0);
        assertFalse(ok2);
    }

    function test_TwapTick_TracksAPriceMove() public {
        PoolKey memory k = _std(true);
        _swap(k, false, -5e15, MAX_PRICE_LIMIT); // push the price up
        (, int24 tickNow,,) = manager.getSlot0(k.toId());
        vm.warp(block.timestamp + WINDOW);
        vm.roll(block.number + 1);
        (int24 avg, bool ok) = hook.twapTick(k, WINDOW);
        assertTrue(ok);
        assertApproxEqAbs(int256(avg), int256(tickNow), 1, "after a full window at the new price, TWAP = that price");
    }

    function testFuzz_NoRevertOnAnyBuy(uint256 amt, bool exactIn, bool tokenIs0, uint16 fillBps, uint16 premium)
        public
    {
        PoolKey memory k = _std(tokenIs0);
        CooldownHook.PoolConfig memory c = _cfg(tokenIs0);
        c.fillBps = uint16(bound(fillBps, 0, 10_000));
        c.maxPremiumBps = premium;
        hook.setPoolConfig(k, c);
        amt = bound(amt, 1, 5e15);
        _buyK(k, tokenIs0, exactIn ? -int256(amt) : int256(amt));
        (uint128 inv, uint128 proceeds) = _book(k);
        // Solvency: the hook holds exactly the inventory and proceeds it reports.
        (Currency t, Currency q) = tokenIs0 ? (currency0, currency1) : (currency1, currency0);
        assertEq(t.balanceOf(address(hook)), inv);
        assertEq(manager.balanceOf(address(hook), q.toId()), proceeds, "proceeds held as claims");
        assertEq(q.balanceOf(address(hook)), 0);
    }
}
