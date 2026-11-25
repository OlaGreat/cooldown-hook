// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {PlanRegistry} from "../src/PlanRegistry.sol";

contract PlanRegistryTest is Test, Deployers {
    CooldownHook hook;
    PlanRegistry reg;
    PoolId pid;

    uint64 constant COOL = 3 days;
    uint32 constant WINDOW = 600;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address alicePay = makeAddr("alicePayout");
    address bobPay = makeAddr("bobPayout");

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        address payable hookAddr = payable(address(flags ^ (0x4444 << 144)));
        deployCodeTo("CooldownHook.sol:CooldownHook", abi.encode(manager, int24(9116), address(this)), hookAddr);
        hook = CooldownHook(hookAddr);
        reg = new PlanRegistry(hook, COOL, address(this));
        hook.transferOwnership(address(reg));

        // TOKEN = currency0, quoted in currency1, price 1.0. Deeper liquidity so test buys barely move the price.
        (key,) = initPool(currency0, currency1, IHooks(hookAddr), 3000, SQRT_PRICE_1_1);
        LIQUIDITY_PARAMS.liquidityDelta = 1e21;
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
        pid = key.toId();
        hook.increaseObservationCardinalityNext(50, pid);
        reg.registerPool(key, _cfg());

        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        t0.transfer(alice, 1_000e18);
        t0.transfer(bob, 1_000e18);
        vm.prank(alice);
        t0.approve(address(reg), type(uint256).max);
        vm.prank(bob);
        t0.approve(address(reg), type(uint256).max);
    }

    // ------------------------------------------------------------------ helpers

    function _cfg() internal pure returns (CooldownHook.PoolConfig memory) {
        return CooldownHook.PoolConfig({
            enabled: true,
            tokenIsCurrency0: true,
            fillBps: 5000,
            maxPremiumBps: 0,
            twapWindow: WINDOW,
            blockCap: type(uint128).max,
            floorSqrtPriceX96: 0
        });
    }

    function _terms(address payout, uint160 minPrice) internal pure returns (PlanRegistry.Terms memory) {
        return PlanRegistry.Terms({maxPerDay: 10e18, minSqrtPriceX96: minPrice, payout: payout});
    }

    function _create(address who, uint128 amount, address payout) internal returns (uint256 id) {
        vm.prank(who);
        id = reg.createPlan(key, amount, amount * 4, _terms(payout, 0));
    }

    function _wait(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
    }

    function _buy(int256 amountIn) internal {
        swap(key, false, amountIn, ZERO_BYTES); // TOKEN0 bought with currency1
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 2);
    }

    function _inv() internal view returns (uint256 inv, uint256 proceeds) {
        (inv, proceeds,,) = hook.books(pid);
    }

    // ------------------------------------------------------------------ cooling-off

    function test_PlanActivatesOnlyAfterCoolingOff() public {
        uint256 id = _create(alice, 100e18, alicePay);
        assertEq(uint8(reg.getPlan(id).status), uint8(PlanRegistry.Status.Pending));

        _wait(COOL - 1);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.activate(id);

        _wait(1);
        reg.activate(id); // anyone may activate
        (uint256 inv,) = _inv();
        assertEq(inv, 100e18, "tokens moved into the hook");
        assertEq(reg.remaining(id), 100e18);
    }

    function test_PendingTokensAreNotSold() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(WINDOW);
        _buy(-1e18);
        assertEq(reg.remaining(id), 100e18);
        (uint256 inv,) = _inv();
        assertEq(inv, 0);
    }

    // ------------------------------------------------------------------ selling and proceeds

    function test_FillsShrinkPlanAndPayProceeds() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(id);
        _buy(-2e18);
        (uint256 inv, uint256 proceeds) = _inv();
        assertEq(proceeds, 1e18, "50% of the 2e18 buy was filled");
        assertEq(reg.remaining(id), inv);
        uint256 owed = reg.claimable(id);
        // Per-share accounting rounds down, so the registry never owes more than it holds (dust stays behind).
        assertLe(owed, proceeds);
        assertApproxEqAbs(owed, proceeds, 1);

        reg.claim(id); // anyone may trigger; money goes to the payout address
        assertEq(currency1.balanceOf(alicePay), owed);
        assertEq(reg.claimable(id), 0);
    }

    function test_TwoPlans_SplitProRata() public {
        uint256 a = _create(alice, 100e18, alicePay);
        uint256 b = _create(bob, 300e18, bobPay);
        _wait(COOL);
        reg.activate(a);
        reg.activate(b);
        _buy(-4e18);
        (uint256 inv, uint256 proceeds) = _inv();
        assertApproxEqAbs(reg.remaining(a) * 3, reg.remaining(b), 3, "remaining 1:3");
        assertApproxEqAbs(reg.claimable(a) * 3, reg.claimable(b), 3, "proceeds 1:3");
        assertLe(reg.remaining(a) + reg.remaining(b), inv);
        assertLe(reg.claimable(a) + reg.claimable(b), proceeds);
        assertApproxEqAbs(reg.claimable(a) + reg.claimable(b), proceeds, 2);
    }

    function test_LateJoinerDoesNotShareEarlierProceeds() public {
        uint256 a = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(a);
        _buy(-2e18); // only alice active: all proceeds hers
        (, uint256 p1) = _inv();

        uint256 b = _create(bob, 100e18, bobPay);
        _wait(COOL);
        reg.activate(b);
        assertApproxEqAbs(reg.claimable(a), p1, 1);
        assertEq(reg.claimable(b), 0, "bob earns nothing from before he joined");
        assertApproxEqAbs(reg.remaining(b), 100e18, 1, "bob's deposit isn't diluted by alice's sales");

        _buy(-2e18);
        (uint256 inv, uint256 p2) = _inv();
        uint256 later = p2 - p1;
        // Split of the later proceeds follows the inventory each held at that time.
        uint256 aliceInv = 100e18 - (p1 * 997 / 1000); // roughly what alice had left (price ~1, 0.3% fee)
        uint256 expectA = later * aliceInv / (aliceInv + 100e18);
        assertApproxEqRel(reg.claimable(a) - p1, expectA, 0.001e18);
        assertApproxEqAbs(reg.claimable(a) + reg.claimable(b), p2, 2, "nothing created or lost");
        assertApproxEqAbs(reg.remaining(a) + reg.remaining(b), inv, 2);
    }

    // ------------------------------------------------------------------ exits

    function test_ExitNeedsNoticeAndCoolingOff() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(id);

        vm.prank(alice);
        vm.expectRevert(PlanRegistry.NoExitNotice.selector);
        reg.exit(id);

        vm.prank(alice);
        reg.noticeExit(id);
        _wait(COOL - 1);
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.exit(id);

        _buy(-2e18); // still selling during the notice
        uint256 left = reg.remaining(id);
        uint256 owed = reg.claimable(id);
        assertLt(left, 100e18);

        _wait(1);
        uint256 balBefore = currency0.balanceOf(alice);
        vm.prank(alice);
        reg.exit(id);
        assertEq(currency0.balanceOf(alice) - balBefore, left, "unsold tokens back to the owner");
        assertEq(currency1.balanceOf(alicePay), owed, "proceeds paid out");
        (uint256 inv,) = _inv();
        assertEq(inv, 0);
        assertEq(uint8(reg.getPlan(id).status), uint8(PlanRegistry.Status.Exited));
    }

    function test_ExitOfOnePlanLeavesOthersWhole() public {
        uint256 a = _create(alice, 100e18, alicePay);
        uint256 b = _create(bob, 100e18, bobPay);
        _wait(COOL);
        reg.activate(a);
        reg.activate(b);
        _buy(-2e18);
        uint256 bLeft = reg.remaining(b);
        uint256 bOwed = reg.claimable(b);
        vm.prank(alice);
        reg.noticeExit(a);
        _wait(COOL);
        vm.prank(alice);
        reg.exit(a);
        assertApproxEqAbs(reg.remaining(b), bLeft, 1);
        assertApproxEqAbs(reg.claimable(b), bOwed, 1);
    }

    function test_PendingPlan_ExitAlsoNeedsNotice() public {
        uint256 id = _create(alice, 100e18, alicePay);
        vm.prank(alice);
        reg.noticeExit(id);
        _wait(COOL);
        vm.expectRevert(PlanRegistry.ExitNoticeGiven.selector);
        reg.activate(id);
        uint256 balBefore = currency0.balanceOf(alice);
        vm.prank(alice);
        reg.exit(id);
        assertEq(currency0.balanceOf(alice) - balBefore, 100e18);
    }

    // ------------------------------------------------------------------ amendments and the floor

    function test_AmendPending_RestartsCoolingOff() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(COOL - 10);
        vm.prank(alice);
        reg.amend(id, _terms(bobPay, 0));
        _wait(10);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.activate(id);
        _wait(COOL - 10);
        reg.activate(id);
    }

    function test_AmendActive_NewTermsOnlyAfterCoolingOff() public {
        uint160 high = TickMath.getSqrtPriceAtTick(50);
        vm.prank(alice);
        uint256 id = reg.createPlan(key, 100e18, 0, _terms(alicePay, high));
        _wait(COOL);
        reg.activate(id);
        assertEq(reg.poolFloor(pid), high, "floor set from the plan");

        // Lower the minimum price: the old (higher) floor keeps applying through the cooling-off.
        vm.prank(alice);
        reg.amend(id, _terms(alicePay, 0));
        assertEq(reg.currentTerms(id).minSqrtPriceX96, high);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.applyTerms(id);
        _buy(-2e18);
        (uint256 inv,) = _inv();
        assertEq(inv, 100e18, "price 1.0 is below the floor: nothing sold");

        _wait(COOL);
        reg.applyTerms(id);
        assertEq(reg.poolFloor(pid), 0);
        _buy(-2e18);
        (inv,) = _inv();
        assertLt(inv, 100e18, "sells once the new terms are in force");
    }

    function test_RaiseMinPrice_IsImmediate() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(id);
        uint160 high = TickMath.getSqrtPriceAtTick(50);
        vm.prank(alice);
        reg.raiseMinPrice(id, high);
        assertEq(reg.poolFloor(pid), high);
        (,,,,,, uint160 hookFloor) = hook.configs(pid);
        assertEq(hookFloor, high, "hook floor updated");

        vm.prank(alice);
        vm.expectRevert(PlanRegistry.NotARaise.selector); // lowering is not a raise
        reg.raiseMinPrice(id, TickMath.getSqrtPriceAtTick(10));
    }

    function test_Floor_IsHighestActiveMinimum() public {
        vm.prank(alice);
        uint256 a = reg.createPlan(key, 100e18, 0, _terms(alicePay, TickMath.getSqrtPriceAtTick(20)));
        vm.prank(bob);
        uint256 b = reg.createPlan(key, 100e18, 0, _terms(bobPay, TickMath.getSqrtPriceAtTick(80)));
        _wait(COOL);
        reg.activate(a);
        assertEq(reg.poolFloor(pid), TickMath.getSqrtPriceAtTick(20));
        reg.activate(b);
        assertEq(reg.poolFloor(pid), TickMath.getSqrtPriceAtTick(80));
        vm.prank(bob);
        reg.noticeExit(b);
        _wait(COOL);
        vm.prank(bob);
        reg.exit(b);
        assertEq(reg.poolFloor(pid), TickMath.getSqrtPriceAtTick(20), "floor falls back after bob leaves");
    }

    // ------------------------------------------------------------------ selling out and starting over

    function test_SoldOut_NewSeriesStartsClean() public {
        CooldownHook.PoolConfig memory c = _cfg();
        c.fillBps = 10_000;
        reg.setPoolParams(key, c);
        uint256 a = _create(alice, 1e15, alicePay);
        _wait(COOL);
        reg.activate(a);
        _buy(-1e17); // far more than alice's inventory: she sells out
        (uint256 inv, uint256 proceeds) = _inv();
        assertEq(inv, 0);

        uint256 b = _create(bob, 100e18, bobPay);
        _wait(COOL);
        reg.activate(b);
        assertEq(reg.remaining(a), 0);
        assertEq(reg.remaining(b), 100e18);
        assertApproxEqAbs(reg.claimable(a), proceeds, 1, "alice keeps her proceeds");
        assertEq(reg.claimable(b), 0);

        _buy(-2e18);
        assertApproxEqAbs(reg.claimable(a), proceeds, 1, "alice earns nothing from bob's sales");
        (, uint256 p2) = _inv();
        assertApproxEqAbs(reg.claimable(b), p2 - proceeds, 2);
        vm.prank(alice);
        reg.noticeExit(a);
        _wait(COOL);
        vm.prank(alice);
        reg.exit(a);
        assertApproxEqAbs(currency1.balanceOf(alicePay), proceeds, 1);
    }

    // ------------------------------------------------------------------ access control

    function test_OnlyPlanOwner() public {
        uint256 id = _create(alice, 100e18, alicePay);
        vm.startPrank(bob);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.amend(id, _terms(bob, 0));
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.noticeExit(id);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.exit(id);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.raiseMinPrice(id, 1);
        vm.stopPrank();
    }

    function test_InsiderCannotTouchHookDirectly() public {
        vm.prank(alice);
        vm.expectRevert();
        hook.withdrawInventory(key, alice, 1);
    }

    // ------------------------------------------------------------------ accounting holds under random use (fuzz)

    function testFuzz_NothingCreatedOrLost(uint96 amtA, uint96 amtB, uint64 buy1, uint64 buy2) public {
        uint128 a_ = uint128(bound(amtA, 1e15, 500e18));
        uint128 b_ = uint128(bound(amtB, 1e15, 500e18));
        int256 x1 = -int256(bound(buy1, 1e12, 5e18));
        int256 x2 = -int256(bound(buy2, 1e12, 5e18));

        uint256 a = _create(alice, a_, alicePay);
        _wait(COOL);
        reg.activate(a);
        _buy(x1);
        uint256 b = _create(bob, b_, bobPay);
        _wait(COOL);
        reg.activate(b);
        _buy(x2);

        (uint256 inv, uint256 proceeds) = _inv();
        uint256 sumRem = reg.remaining(a) + reg.remaining(b);
        uint256 sumOwed = reg.claimable(a) + reg.claimable(b);
        assertLe(sumRem, inv, "plans never own more than the inventory");
        assertLe(inv - sumRem, 2, "and at most rounding dust is unowned");
        assertLe(sumOwed, proceeds, "plans are never owed more than was earned");
        assertLe(proceeds - sumOwed, 2);

        reg.claim(a);
        reg.claim(b);
        assertApproxEqAbs(currency1.balanceOf(alicePay) + currency1.balanceOf(bobPay), proceeds, 2);
    }
}
