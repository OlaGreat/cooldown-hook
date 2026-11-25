// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CooldownHook} from "../../src/CooldownHook.sol";
import {PlanRegistry} from "../../src/PlanRegistry.sol";
import {CooldownFixture} from "../utils/CooldownFixture.sol";

/// @dev Drives the system with random but valid-looking actions. Calls that the contracts reject are fine: the
///      invariants must hold whatever happens.
contract CooldownHandler is Test {
    CooldownHook public hook;
    PlanRegistry public reg;
    PoolSwapTest public router;
    PoolKey public key;
    Currency public c0;
    Currency public c1;
    address[2] public insiders;

    uint256[] public planIds;
    uint256 public offeredAtRollover; // TOKEN the hook held right after the last rollover
    uint256 public soldSinceRollover; // TOKEN sold from inventory by buys since then
    uint256 public paceAtRollover; // sum of one epoch of pace over active plans at the last rollover
    uint256 public calls;
    // Coverage counters: show the random runs reach the interesting paths.
    uint256 public totalSold;
    uint256 public rollovers;
    uint256 public activations;
    uint256 public exits;
    uint256 public claims;

    uint160 constant MIN_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 constant MAX_LIMIT = TickMath.MAX_SQRT_PRICE - 1;

    constructor(CooldownHook h, PlanRegistry r, PoolSwapTest sr, PoolKey memory k, address a, address b) {
        hook = h;
        reg = r;
        router = sr;
        key = k;
        c0 = k.currency0;
        c1 = k.currency1;
        insiders = [a, b];
        MockERC20(Currency.unwrap(c0)).approve(address(sr), type(uint256).max);
        MockERC20(Currency.unwrap(c1)).approve(address(sr), type(uint256).max);
    }

    function planCount() external view returns (uint256) {
        return planIds.length;
    }

    function _inv() internal view returns (uint256 inv) {
        (inv,,,) = hook.books(key.toId());
    }

    function _swap(bool zeroForOne, int256 amount) internal {
        try router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: zeroForOne ? MIN_LIMIT : MAX_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {}
            catch {}
    }

    // ------------------------------------------------------------------ market

    function buy(uint256 amount, bool exactOut) external {
        calls++;
        amount = bound(amount, 1e9, 20e18);
        uint256 before = _inv();
        _swap(false, exactOut ? int256(amount) : -int256(amount)); // TOKEN = currency0: buy is oneForZero
        soldSinceRollover += before - _inv();
        totalSold += before - _inv();
    }

    function sell(uint256 amount) external {
        calls++;
        amount = bound(amount, 1e9, 20e18);
        _swap(true, -int256(amount));
    }

    function warp(uint256 secs) external {
        calls++;
        secs = bound(secs, 1, 2 days);
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
    }

    function rollover() external {
        calls++;
        try reg.rollover(key) {
            rollovers++;
            offeredAtRollover = _inv();
            soldSinceRollover = 0;
            uint256[] memory act = reg.activePlans(key.toId());
            uint256 sum;
            for (uint256 i; i < act.length; i++) {
                sum += uint256(reg.currentTerms(act[i]).maxPerDay) * reg.epochLength() / 1 days;
            }
            paceAtRollover = sum;
        } catch {}
    }

    function nextEpoch() external {
        calls++;
        uint256 e = reg.epochLength();
        vm.warp((block.timestamp / e + 1) * e + 1);
        vm.roll(block.number + 1);
    }

    // ------------------------------------------------------------------ insiders

    /// @dev A whole plan lifecycle up to "on sale": create, wait out the cooling-off, activate, roll over.
    function planGoesLive(uint256 who, uint256 amount, uint256 pace) external {
        calls++;
        address a = insiders[who % 2];
        amount = bound(amount, 1e15, 200e18);
        pace = bound(pace, 1e15, 50e18);
        vm.prank(a);
        try reg.createPlan(
            key, uint128(amount), 0, PlanRegistry.Terms({maxPerDay: uint128(pace), minSqrtPriceX96: 0, payout: a})
        ) returns (
            uint256 id
        ) {
            planIds.push(id);
            vm.warp(block.timestamp + reg.coolingOff());
            vm.roll(block.number + 1);
            try reg.activate(id) {
                activations++;
            } catch {}
            this.nextEpoch();
            this.rollover();
        } catch {}
    }

    function createPlan(uint256 who, uint256 amount, uint256 pace, int256 minTick) external {
        calls++;
        address a = insiders[who % 2];
        amount = bound(amount, 1e15, 200e18);
        pace = bound(pace, 1e15, 50e18);
        minTick = bound(minTick, -200, 200);
        uint160 minP = minTick % 3 == 0 ? 0 : TickMath.getSqrtPriceAtTick(int24(minTick));
        vm.prank(a);
        try reg.createPlan(
            key, uint128(amount), 0, PlanRegistry.Terms({maxPerDay: uint128(pace), minSqrtPriceX96: minP, payout: a})
        ) returns (
            uint256 id
        ) {
            planIds.push(id);
        } catch {}
    }

    function _pick(uint256 i) internal view returns (uint256 id, address owner) {
        if (planIds.length == 0) return (0, address(0));
        id = planIds[i % planIds.length];
        owner = reg.getPlan(id).owner;
    }

    function activate(uint256 i) external {
        calls++;
        (uint256 id,) = _pick(i);
        if (id != 0) {
            try reg.activate(id) {
                activations++;
            } catch {}
        }
    }

    function noticeExit(uint256 i) external {
        calls++;
        (uint256 id, address o) = _pick(i);
        if (id == 0) return;
        vm.prank(o);
        try reg.noticeExit(id) {} catch {}
    }

    function exit(uint256 i) external {
        calls++;
        (uint256 id, address o) = _pick(i);
        if (id == 0) return;
        vm.prank(o);
        try reg.exit(id) {
            exits++;
        } catch {}
    }

    function claim(uint256 i) external {
        calls++;
        (uint256 id,) = _pick(i);
        if (id != 0) {
            try reg.claim(id) {
                claims++;
            } catch {}
        }
    }

    function raiseMinPrice(uint256 i, int256 tick) external {
        calls++;
        (uint256 id, address o) = _pick(i);
        if (id == 0) return;
        tick = bound(tick, -200, 200);
        vm.prank(o);
        try reg.raiseMinPrice(id, TickMath.getSqrtPriceAtTick(int24(tick))) {} catch {}
    }
}

contract CooldownInvariantTest is CooldownFixture {
    PlanRegistry reg;
    CooldownHandler handler;
    PoolKey k;
    PoolId pid;

    function setUp() public {
        _setUpManagerAndHook();
        reg = new PlanRegistry(hook, 1 days, address(this));
        hook.transferOwnership(address(reg));
        (k,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e22, salt: 0}), ZERO_BYTES
        );
        pid = k.toId();
        hook.increaseObservationCardinalityNext(50, pid);
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = 5000;
        c.maxPremiumBps = 300; // fills also after small dips, so random sells don't block them all
        reg.registerPool(k, c, 0);

        address a = makeAddr("insiderA");
        address b = makeAddr("insiderB");
        reg.setInsider(k, a, true);
        reg.setInsider(k, b, true);
        handler = new CooldownHandler(hook, reg, swapRouter, k, a, b);
        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        MockERC20 t1 = MockERC20(Currency.unwrap(currency1));
        address[2] memory who = [a, b];
        for (uint256 i; i < 2; i++) {
            t0.transfer(who[i], 1e24);
            vm.prank(who[i]);
            t0.approve(address(reg), type(uint256).max);
        }
        t0.transfer(address(handler), 1e26);
        t1.transfer(address(handler), 1e26);
        targetContract(address(handler));
    }

    function _sums() internal view returns (uint256 remaining, uint256 owed, uint256 onSale) {
        uint256 n = handler.planCount();
        for (uint256 i; i < n; i++) {
            uint256 id = handler.planIds(i);
            remaining += reg.remaining(id);
            owed += reg.claimable(id);
            onSale += reg.onSale(id);
        }
    }

    function _book() internal view returns (uint256 inv, uint256 proceeds) {
        (inv, proceeds,,) = hook.books(pid);
    }

    /// The hook holds exactly the TOKEN inventory it reports, and its proceeds as PoolManager claims.
    function invariant_HookIsSolvent() public view {
        (uint256 inv, uint256 proceeds) = _book();
        assertEq(currency0.balanceOf(address(hook)), inv, "TOKEN held == inventory");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), proceeds, "claims held == proceeds");
        assertEq(currency1.balanceOf(address(hook)), 0, "no loose quote tokens");
    }

    /// Plans never own more TOKEN than the hook and the registry hold between them; the gap is rounding dust.
    function invariant_PlansNeverOwnMoreThanIsHeld() public view {
        (uint256 inv,) = _book();
        uint256 held = inv + currency0.balanceOf(address(reg));
        (uint256 remaining,,) = _sums();
        assertLe(remaining, held);
        assertLe(held - remaining, 1e6, "unowned dust stays tiny");
    }

    /// Plans are never owed more than fills earned; the gap is rounding dust.
    function invariant_PlansNeverOwedMoreThanEarned() public view {
        (, uint256 proceeds) = _book();
        (, uint256 owed,) = _sums();
        assertLe(owed, proceeds);
        assertLe(proceeds - owed, 1e6, "unowed dust stays tiny");
    }

    /// What plans have on sale is what the hook holds.
    function invariant_OnSaleIsTheInventory() public view {
        (uint256 inv,) = _book();
        (,, uint256 onSale) = _sums();
        assertLe(onSale, inv);
        assertLe(inv - onSale, 1e6);
    }

    /// Between rollovers, buys never take more than was put on sale, which is at most one epoch of pace.
    function invariant_PaceRespected() public view {
        assertLe(handler.soldSinceRollover(), handler.offeredAtRollover());
        assertLe(handler.offeredAtRollover(), handler.paceAtRollover() + 1e6);
    }

    /// The hook's floor is the highest minimum price among plans with a tranche on sale.
    function invariant_FloorIsHighestMinimumOnSale() public view {
        uint256 n = handler.planCount();
        uint160 expected;
        for (uint256 i; i < n; i++) {
            PlanRegistry.Plan memory p = reg.getPlan(handler.planIds(i));
            if (p.status != PlanRegistry.Status.Active || p.shares == 0) continue;
            uint160 m = reg.currentTerms(handler.planIds(i)).minSqrtPriceX96;
            if (m > expected) expected = m; // TOKEN = currency0: a higher sqrtPrice is a higher price
        }
        (,,,,,, uint160 hookFloor) = hook.configs(pid);
        assertEq(reg.poolFloor(pid), expected);
        assertEq(hookFloor, expected, "hook and registry agree");
    }

    /// Not a property: logs what each run reached, to show the invariants are exercised on real fills.
    function afterInvariant() public {
        emit log_named_uint("tokens sold by fills", handler.totalSold());
        emit log_named_uint("rollovers", handler.rollovers());
        emit log_named_uint("activations", handler.activations());
        emit log_named_uint("exits", handler.exits());
        emit log_named_uint("claims", handler.claims());
    }
}
