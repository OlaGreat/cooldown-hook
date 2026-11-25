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
    uint64 constant EPOCH = 1 days;
    uint32 constant WINDOW = 600;
    uint128 constant PACE = 10e18; // per day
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
        deployCodeTo("CooldownHook.sol:CooldownHook", abi.encode(manager, int24(9116), EPOCH, address(this)), hookAddr);
        hook = CooldownHook(hookAddr);
        reg = new PlanRegistry(hook, COOL, address(this));
        hook.transferOwnership(address(reg));

        // TOKEN = currency0, quoted in currency1, price 1.0. Deep liquidity so test buys barely move the price.
        (key,) = initPool(currency0, currency1, IHooks(hookAddr), 3000, SQRT_PRICE_1_1);
        LIQUIDITY_PARAMS.liquidityDelta = 1e22;
        LIQUIDITY_PARAMS.tickLower = -6000;
        LIQUIDITY_PARAMS.tickUpper = 6000;
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
        pid = key.toId();
        hook.increaseObservationCardinalityNext(50, pid);
        reg.registerPool(key, _cfg(5000), 0);
        reg.setInsider(key, alice, true);
        reg.setInsider(key, bob, true);

        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        t0.transfer(alice, 1_000e18);
        t0.transfer(bob, 1_000e18);
        vm.prank(alice);
        t0.approve(address(reg), type(uint256).max);
        vm.prank(bob);
        t0.approve(address(reg), type(uint256).max);
    }

    // ------------------------------------------------------------------ helpers

    function _cfg(uint16 fillBps) internal pure returns (CooldownHook.PoolConfig memory) {
        return CooldownHook.PoolConfig({
            enabled: true,
            tokenIsCurrency0: true,
            fillBps: fillBps,
            maxPremiumBps: 0,
            twapWindow: WINDOW,
            blockCap: type(uint128).max,
            floorSqrtPriceX96: 0
        });
    }

    function _terms(address payout, uint128 pace, uint160 minPrice) internal pure returns (PlanRegistry.Terms memory) {
        return PlanRegistry.Terms({maxPerDay: pace, minSqrtPriceX96: minPrice, payout: payout});
    }

    function _create(address who, uint128 amount, address payout) internal returns (uint256) {
        return _createP(who, amount, payout, PACE, 0);
    }

    function _createP(address who, uint128 amount, address payout, uint128 pace, uint160 minPrice)
        internal
        returns (uint256 id)
    {
        vm.prank(who);
        id = reg.createPlan(key, amount, amount * 4, _terms(payout, pace, minPrice));
    }

    function _wait(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
        vm.roll(block.number + 1);
    }

    /// @dev Jump to the start of the next epoch.
    function _nextEpoch() internal {
        vm.warp((block.timestamp / EPOCH + 1) * EPOCH);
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

    /// @dev A plan that has passed its cooling-off, is active, and has its first tranche on sale.
    function _livePlan(address who, uint128 amount, address payout, uint128 pace) internal returns (uint256 id) {
        id = _createP(who, amount, payout, pace, 0);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(key);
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
        assertEq(inv, 0, "nothing on sale before the next rollover");

        _nextEpoch();
        reg.rollover(key);
        (inv,) = _inv();
        assertEq(inv, PACE, "one day of pace on sale");
        assertEq(reg.onSale(id), PACE);
        assertEq(reg.remaining(id), 100e18);
    }

    function test_PendingTokensAreNotSold() public {
        uint256 id = _create(alice, 100e18, alicePay);
        _nextEpoch();
        reg.rollover(key);
        _buy(-1e18);
        assertEq(reg.remaining(id), 100e18);
        (uint256 inv,) = _inv();
        assertEq(inv, 0);
    }

    // ------------------------------------------------------------------ pace and epochs

    function test_PaceCapsSalesPerEpoch() public {
        reg.setPoolParams(key, _cfg(10_000), 0); // fill buys fully from inventory while it lasts
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        _buy(-50e18); // wants far more than one day of pace
        assertEq(reg.onSale(id), 0, "today's tranche sold out");
        assertEq(reg.remaining(id), 90e18, "no more than the pace sold");
        _buy(-50e18);
        assertEq(reg.remaining(id), 90e18, "nothing more until the next epoch");

        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(id), PACE);
        _buy(-50e18);
        assertEq(reg.remaining(id), 80e18);
    }

    function test_UnsoldTrancheReturnsAtRollover() public {
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        _buy(-2e18); // sells about 1e18 of the 10e18 tranche
        uint256 left = reg.remaining(id);
        assertLt(left, 100e18);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.remaining(id), left, "nothing lost at rollover");
        assertEq(reg.onSale(id), PACE, "a full day of pace is on sale again");
        assertEq(reg.getPlan(id).reserve, left - PACE);
    }

    function test_RolloverOncePerEpoch() public {
        _livePlan(alice, 100e18, alicePay, PACE);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.rollover(key);
    }

    function test_NoRollover_SellingSlowsDown() public {
        reg.setPoolParams(key, _cfg(10_000), 0);
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        _nextEpoch();
        _nextEpoch(); // two epochs pass with nobody calling rollover
        _buy(-50e18);
        assertEq(reg.remaining(id), 90e18, "only the old tranche was on sale");
    }

    function test_LastTrancheIsWhatIsLeft() public {
        reg.setPoolParams(key, _cfg(10_000), 0);
        uint256 id = _livePlan(alice, 15e18, alicePay, PACE);
        _buy(-50e18);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(id), 5e18, "tranche = pace or the rest, whichever is smaller");
    }

    // ------------------------------------------------------------------ proceeds and several plans

    function test_ClaimProceeds() public {
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        _buy(-2e18);
        (, uint256 proceeds) = _inv();
        assertEq(proceeds, 0.997e18, "50% of the 2e18 buy was filled, less the 0.3% LP fee donated to LPs");
        uint256 owed = reg.claimable(id);
        // Per-share accounting rounds down, so the registry never owes more than it holds (dust stays behind).
        assertLe(owed, proceeds);
        assertApproxEqAbs(owed, proceeds, 1);
        reg.claim(id); // anyone may trigger; money goes to the payout address
        assertEq(currency1.balanceOf(alicePay), owed);
        assertEq(reg.claimable(id), 0);
    }

    function test_FillsSplitByPace() public {
        // Same deposits, different paces: bob's plan sells three times as fast (L8).
        uint256 a = _createP(alice, 100e18, alicePay, 10e18, 0);
        uint256 b = _createP(bob, 100e18, bobPay, 30e18, 0);
        _wait(COOL);
        reg.activate(a);
        reg.activate(b);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(a), 10e18);
        assertEq(reg.onSale(b), 30e18);

        _buy(-4e18);
        (uint256 inv, uint256 proceeds) = _inv();
        assertApproxEqAbs(reg.claimable(a) * 3, reg.claimable(b), 3, "proceeds 1:3");
        assertApproxEqAbs((10e18 - reg.onSale(a)) * 3, 30e18 - reg.onSale(b), 3, "sold 1:3");
        assertLe(reg.onSale(a) + reg.onSale(b), inv);
        assertLe(reg.claimable(a) + reg.claimable(b), proceeds);
    }

    function test_LateJoinerDoesNotShareEarlierProceeds() public {
        uint256 a = _livePlan(alice, 100e18, alicePay, PACE);
        _buy(-2e18); // only alice on sale
        (, uint256 p1) = _inv();

        uint256 b = _create(bob, 100e18, bobPay);
        _wait(COOL);
        reg.activate(b);
        _nextEpoch();
        reg.rollover(key);
        assertApproxEqAbs(reg.claimable(a), p1, 1);
        assertEq(reg.claimable(b), 0, "bob earns nothing from before he joined");
        assertEq(reg.remaining(b), 100e18);

        _buy(-2e18); // both on sale with equal tranches: later proceeds split evenly
        (, uint256 p2) = _inv();
        assertApproxEqAbs(reg.claimable(a) - p1, reg.claimable(b), 2);
        // Each crediting rounds down by under 1 wei per plan: owed never exceeds earned, and the gap is dust.
        uint256 owed = reg.claimable(a) + reg.claimable(b);
        assertLe(owed, p2, "never owed more than earned");
        assertLe(p2 - owed, 4, "nothing lost beyond rounding dust");
    }

    // ------------------------------------------------------------------ volume cap (L7)

    function test_VolumeCap_NoHistoryNoSales() public {
        reg.setPoolParams(key, _cfg(5000), 2000);
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        assertEq(reg.onSale(id), 0, "no organic volume recorded yet, so nothing on sale");
    }

    function test_VolumeCap_SharesOfOrganicVolume() public {
        reg.setPoolParams(key, _cfg(5000), 2000); // plans may sell 20% of average organic buy volume
        uint256 id = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(key); // nothing recorded yet → nothing on sale
        uint64 e = hook.epochOf(block.timestamp);
        _buy(-1e18); // organic: all through the AMM
        uint256 organic = hook.organicBuyVolume(pid, e);
        assertGt(organic, 0);

        _nextEpoch();
        reg.rollover(key);
        (uint256 avg, uint256 n) = reg.volumeAverage(pid);
        // Recorded: the registration epoch, the empty epochs of the cooling-off, and the epoch with the buy.
        assertGt(n, 1);
        assertEq(avg, organic / n);
        assertEq(reg.onSale(id), avg * 2000 / 10_000, "tranche cut down to the volume cap");
        assertLt(reg.onSale(id), PACE);
    }

    function test_VolumeCap_OneDaySpikeIsAveragedOut() public {
        reg.setPoolParams(key, _cfg(5000), 2000);
        // 28 epochs of steady organic buying, then one epoch of wash-sized buying.
        for (uint256 i; i < 28; i++) {
            _nextEpoch();
            reg.rollover(key);
            _buy(-1e17);
        }
        _nextEpoch();
        reg.rollover(key);
        (uint256 steady, uint256 n) = reg.volumeAverage(pid);
        assertEq(n, 28, "window is full");
        _buy(-28e17); // 28 times a normal day
        _nextEpoch();
        reg.rollover(key);
        (uint256 after_,) = reg.volumeAverage(pid);
        assertLt(after_, steady * 2 + steady / 10, "a 28x day roughly doubles the average, not 28x");
        assertGt(after_, steady);
    }

    function test_VolumeCap_FillsDoNotRaiseTheCap() public {
        // With fills on, only the AMM part of each buy counts.
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        uint64 e = hook.epochOf(block.timestamp);
        _buy(-2e18);
        uint256 sold = 100e18 - reg.remaining(id);
        assertGt(sold, 0);
        uint256 organic = hook.organicBuyVolume(pid, e);
        assertApproxEqRel(organic, 1e18, 0.01e18, "about half the buy went through the AMM");
    }

    // ------------------------------------------------------------------ exits

    function test_ExitNeedsNoticeAndCoolingOff() public {
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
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
        assertEq(currency0.balanceOf(alice) - balBefore, left, "reserve + unsold tranche back to the owner");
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
        _nextEpoch();
        reg.rollover(key);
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
        reg.amend(id, _terms(bobPay, PACE, 0));
        _wait(10);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.activate(id);
        _wait(COOL - 10);
        reg.activate(id);
    }

    function test_AmendPace_OnlyAfterCoolingOff() public {
        uint256 id = _livePlan(alice, 500e18, alicePay, PACE);
        vm.prank(alice);
        reg.amend(id, _terms(alicePay, 50e18, 0)); // speed up five times
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(id), PACE, "old pace during the cooling-off");
        _wait(COOL);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(id), 50e18, "new pace once in force");
    }

    function test_AmendMinPrice_OnlyAfterCoolingOff() public {
        uint160 minP = TickMath.getSqrtPriceAtTick(-50); // just below the pool price of 1.0
        uint256 id = _createP(alice, 100e18, alicePay, PACE, minP);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.poolFloor(pid), minP, "floor set from the plan on sale");

        vm.prank(alice);
        reg.amend(id, _terms(alicePay, PACE, 0)); // drop the minimum price
        assertEq(reg.currentTerms(id).minSqrtPriceX96, minP, "old minimum still in force");
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.applyTerms(id);
        assertEq(reg.poolFloor(pid), minP);

        _wait(COOL);
        reg.applyTerms(id);
        assertEq(reg.poolFloor(pid), 0, "new terms in force after the cooling-off");
    }

    function test_RaiseMinPrice_IsImmediate() public {
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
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

    function test_Floor_IsHighestMinimumOnSale() public {
        uint256 a = _createP(alice, 100e18, alicePay, PACE, TickMath.getSqrtPriceAtTick(-80));
        uint256 b = _createP(bob, 100e18, bobPay, PACE, TickMath.getSqrtPriceAtTick(-20));
        _wait(COOL);
        reg.activate(a);
        reg.activate(b);
        assertEq(reg.poolFloor(pid), 0, "nothing on sale yet");
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.poolFloor(pid), TickMath.getSqrtPriceAtTick(-20), "highest minimum of the plans on sale");
        vm.prank(bob);
        reg.noticeExit(b);
        _wait(COOL);
        vm.prank(bob);
        reg.exit(b);
        assertEq(reg.poolFloor(pid), TickMath.getSqrtPriceAtTick(-80), "floor falls back after bob leaves");
    }

    function test_PlanAskingAboveMarket_SitsOutWithoutBlockingOthers() public {
        // A plan with a minimum price far above the market must not freeze everyone else's sales.
        uint256 greedy = _createP(bob, 1e15, bobPay, PACE, TickMath.getSqrtPriceAtTick(5000));
        uint256 a = _create(alice, 100e18, alicePay);
        _wait(COOL);
        reg.activate(greedy);
        reg.activate(a);
        _nextEpoch();
        reg.rollover(key);
        assertEq(reg.onSale(greedy), 0, "above-market plan sits this epoch out");
        assertEq(reg.onSale(a), PACE);
        assertEq(reg.poolFloor(pid), 0, "and doesn't set the floor");
        _buy(-2e18);
        assertLt(reg.remaining(a), 100e18, "alice still sells");
        assertEq(reg.remaining(greedy), 1e15);
    }

    // ------------------------------------------------------------------ checks and access control

    function test_ZeroPaceRejected() public {
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.ZeroPace.selector);
        reg.createPlan(key, 1e18, 0, _terms(alicePay, 0, 0));
    }

    function test_OnlyPlanOwner() public {
        uint256 id = _create(alice, 100e18, alicePay);
        vm.startPrank(bob);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.amend(id, _terms(bob, PACE, 0));
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.noticeExit(id);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.exit(id);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.raiseMinPrice(id, 1);
        vm.stopPrank();
    }

    function test_OnlyApprovedInsidersCanCreatePlans() public {
        address stranger = makeAddr("stranger");
        MockERC20(Currency.unwrap(currency0)).transfer(stranger, 1e18);
        vm.startPrank(stranger);
        MockERC20(Currency.unwrap(currency0)).approve(address(reg), type(uint256).max);
        vm.expectRevert(PlanRegistry.NotApprovedInsider.selector);
        reg.createPlan(key, 1e18, 0, _terms(stranger, PACE, 0));
        vm.stopPrank();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", stranger));
        reg.setInsider(key, stranger, true); // only the admin approves
    }

    function test_RevokingAnInsiderLeavesTheirPlansAlone() public {
        uint256 id = _livePlan(alice, 100e18, alicePay, PACE);
        reg.setInsider(key, alice, false);
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.NotApprovedInsider.selector);
        reg.createPlan(key, 1e18, 0, _terms(alicePay, PACE, 0)); // no new plans
        _buy(-2e18);
        assertLt(reg.remaining(id), 100e18, "existing plan still sells");
        vm.prank(alice);
        reg.noticeExit(id);
        _wait(COOL);
        vm.prank(alice);
        reg.exit(id); // and can still leave
        assertGt(currency1.balanceOf(alicePay), 0);
    }

    function test_InsiderCannotTouchHookDirectly() public {
        vm.prank(alice);
        vm.expectRevert();
        hook.withdrawInventory(key, alice, 1);
    }

    // ------------------------------------------------------------------ accounting holds under random use (fuzz)

    function testFuzz_NothingCreatedOrLost(uint96 amtA, uint96 amtB, uint96 paceB, uint64 buy1, uint64 buy2) public {
        uint128 a_ = uint128(bound(amtA, 1e15, 500e18));
        uint128 b_ = uint128(bound(amtB, 1e15, 500e18));
        uint128 pb = uint128(bound(paceB, 1e12, 100e18));
        int256 x1 = -int256(bound(buy1, 1e12, 30e18));
        int256 x2 = -int256(bound(buy2, 1e12, 30e18));

        uint256 a = _create(alice, a_, alicePay);
        uint256 b = _createP(bob, b_, bobPay, pb, 0);
        _wait(COOL);
        reg.activate(a);
        _nextEpoch();
        reg.rollover(key);
        _buy(x1);
        reg.activate(b);
        _nextEpoch();
        reg.rollover(key);
        _buy(x2);

        (uint256 inv, uint256 proceeds) = _inv();
        uint256 held = inv + currency0.balanceOf(address(reg));
        uint256 sumRem = reg.remaining(a) + reg.remaining(b);
        uint256 sumOwed = reg.claimable(a) + reg.claimable(b);
        assertLe(sumRem, held, "plans never own more tokens than are held");
        assertLe(held - sumRem, 3, "and at most rounding dust is unowned");
        assertLe(sumOwed, proceeds, "plans are never owed more than was earned");
        assertLe(proceeds - sumOwed, 3);

        reg.claim(a);
        reg.claim(b);
        assertApproxEqAbs(currency1.balanceOf(alicePay) + currency1.balanceOf(bobPay), proceeds, 3);
    }
}
