// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {PlanRegistry} from "../src/PlanRegistry.sol";
import {CooldownFixture, FeeOnTransferToken} from "./utils/CooldownFixture.sol";

/// @dev Payout address that tries to re-enter the registry when it receives ETH.
contract ReentrantPayout {
    PlanRegistry public reg;
    uint256 public planId;
    bool public armed;

    function arm(PlanRegistry r, uint256 id) external {
        reg = r;
        planId = id;
        armed = true;
    }

    receive() external payable {
        if (armed) reg.claim(planId);
    }
}

/// @notice Edge cases and inputs for PlanRegistry: every revert, limits, other pool shapes, epochs and volume.
contract PlanRegistryEdgeTest is CooldownFixture {
    using StateLibrary for IPoolManager;
    PlanRegistry reg;
    PoolKey k; // TOKEN = currency0, deep liquidity at price 1.0
    PoolId pid;

    uint64 constant COOL = 3 days;
    uint128 constant PACE = 10e18;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address alicePay = makeAddr("alicePayout");

    function setUp() public {
        _setUpManagerAndHook();
        reg = new PlanRegistry(hook, COOL, address(this));
        hook.transferOwnership(address(reg));
        k = _deepPool(3000, 60);
        pid = k.toId();
        reg.registerPool(k, _rcfg(true, 5000), 0);
        reg.setInsider(k, alice, true);
        reg.setInsider(k, bob, true);
        _fund(alice, currency0);
        _fund(bob, currency0);
    }

    // ------------------------------------------------------------------ helpers

    function _deepPool(uint24 fee, int24 spacing) internal returns (PoolKey memory p) {
        (p,) = initPool(currency0, currency1, IHooks(address(hook)), fee, spacing, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            p, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e22, salt: 0}), ZERO_BYTES
        );
        hook.increaseObservationCardinalityNext(20, p.toId());
    }

    function _rcfg(bool tokenIs0, uint16 fillBps) internal pure returns (CooldownHook.PoolConfig memory c) {
        c = _cfg(tokenIs0);
        c.fillBps = fillBps;
    }

    function _fund(address who, Currency c) internal {
        MockERC20(Currency.unwrap(c)).transfer(who, 10_000e18);
        vm.prank(who);
        MockERC20(Currency.unwrap(c)).approve(address(reg), type(uint256).max);
    }

    function _t(address payout, uint128 pace, uint160 minP) internal pure returns (PlanRegistry.Terms memory) {
        return PlanRegistry.Terms({maxPerDay: pace, minSqrtPriceX96: minP, payout: payout});
    }

    function _create(address who, PoolKey memory p, uint128 amount, uint128 pace, uint160 minP, address payout)
        internal
        returns (uint256 id)
    {
        vm.prank(who);
        id = reg.createPlan(p, amount, 0, _t(payout, pace, minP));
    }

    function _wait(uint256 s) internal {
        vm.warp(block.timestamp + s);
        vm.roll(block.number + 1);
    }

    function _nextEpoch() internal {
        vm.warp((block.timestamp / hook.EPOCH_LENGTH() + 1) * hook.EPOCH_LENGTH());
        vm.roll(block.number + 1);
    }

    function _buy(PoolKey memory p, bool tokenIs0, int256 amt) internal {
        _buyK(p, tokenIs0, amt);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 2);
    }

    function _live(address who, uint128 amount, uint128 pace) internal returns (uint256 id) {
        id = _create(who, k, amount, pace, 0, alicePay);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(k);
    }

    function _exit(address who, uint256 id) internal {
        vm.prank(who);
        reg.noticeExit(id);
        _wait(COOL);
        vm.prank(who);
        reg.exit(id);
    }

    // ------------------------------------------------------------------ admin reverts

    function test_RegisterTwice_Reverts() public {
        vm.expectRevert(PlanRegistry.PoolAlreadyRegistered.selector);
        reg.registerPool(k, _rcfg(true, 5000), 0);
    }

    function test_UnregisteredPool_Reverts() public {
        PoolKey memory other = _deepPool(500, 10);
        vm.expectRevert(PlanRegistry.PoolNotRegistered.selector);
        reg.rollover(other);
        vm.expectRevert(PlanRegistry.PoolNotRegistered.selector);
        reg.setInsider(other, alice, true);
        vm.expectRevert(PlanRegistry.PoolNotRegistered.selector);
        reg.setPoolParams(other, _rcfg(true, 5000), 0);
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.PoolNotRegistered.selector);
        reg.createPlan(other, 1e18, 0, _t(alicePay, PACE, 0));
    }

    function test_VolumeCapAbove100Percent_Reverts() public {
        vm.expectRevert(PlanRegistry.BadParams.selector);
        reg.setPoolParams(k, _rcfg(true, 5000), 10_001);
        reg.setPoolParams(k, _rcfg(true, 5000), 10_000); // exactly 100% is allowed
    }

    function test_SetPoolParams_CannotFlipTheTokenSide() public {
        reg.setPoolParams(k, _rcfg(false, 4000), 0);
        (, bool t0, uint16 fill,,,,) = hook.configs(pid);
        assertTrue(t0, "side unchanged");
        assertEq(fill, 4000, "other params applied");
    }

    function test_AdminOnly() public {
        PoolKey memory other = _deepPool(500, 10);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", alice));
        reg.setPoolParams(k, _rcfg(true, 5000), 0);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", alice));
        reg.registerPool(other, _rcfg(true, 5000), 0);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ plan input reverts

    function test_CreatePlan_BadInputs() public {
        vm.startPrank(alice);
        vm.expectRevert(PlanRegistry.ZeroAmount.selector);
        reg.createPlan(k, 0, 0, _t(alicePay, PACE, 0));
        vm.expectRevert(PlanRegistry.ZeroPayout.selector);
        reg.createPlan(k, 1e18, 0, _t(address(0), PACE, 0));
        vm.expectRevert(PlanRegistry.ZeroPace.selector);
        reg.createPlan(k, 1e18, 0, _t(alicePay, 0, 0));
        vm.stopPrank();
    }

    function test_CreatePlan_FeeOnTransferToken_Reverts() public {
        FeeOnTransferToken fee = new FeeOnTransferToken();
        MockERC20 other = new MockERC20("Q", "Q", 18);
        bool feeIs0 = address(fee) < address(other);
        (Currency c0, Currency c1) = feeIs0
            ? (Currency.wrap(address(fee)), Currency.wrap(address(other)))
            : (Currency.wrap(address(other)), Currency.wrap(address(fee)));
        (PoolKey memory p,) = initPool(c0, c1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        reg.registerPool(p, _rcfg(feeIs0, 5000), 0);
        reg.setInsider(p, alice, true);
        fee.mint(alice, 1e24);
        vm.startPrank(alice);
        fee.approve(address(reg), type(uint256).max);
        vm.expectRevert(PlanRegistry.FeeOnTransferToken.selector);
        reg.createPlan(p, 1e18, 0, _t(alicePay, PACE, 0));
        vm.stopPrank();
    }

    function test_AmendBadInputs() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        vm.startPrank(alice);
        vm.expectRevert(PlanRegistry.ZeroPayout.selector);
        reg.amend(id, _t(address(0), PACE, 0));
        vm.expectRevert(PlanRegistry.ZeroPace.selector);
        reg.amend(id, _t(alicePay, 0, 0));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ status machine: every wrong-state call

    function test_WrongStates() public {
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.activate(999); // no such plan
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.claim(id); // pending
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.applyTerms(id); // pending
        _wait(COOL);
        reg.activate(id);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.activate(id); // already active
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.applyTerms(id); // no amendment waiting

        vm.startPrank(alice);
        reg.noticeExit(id);
        vm.expectRevert(PlanRegistry.ExitNoticeGiven.selector);
        reg.noticeExit(id);
        vm.expectRevert(PlanRegistry.ExitNoticeGiven.selector);
        reg.amend(id, _t(alicePay, PACE, 0));
        vm.stopPrank();

        _wait(COOL);
        vm.prank(alice);
        reg.exit(id);
        vm.startPrank(alice);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.exit(id);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.raiseMinPrice(id, 1);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.noticeExit(id);
        vm.stopPrank();
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.claim(id);
        assertEq(reg.remaining(id), 0);
        assertEq(reg.claimable(id), 0);
    }

    function test_ExitExactlyAtTheDeadline() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        vm.prank(alice);
        reg.noticeExit(id);
        uint64 at = reg.getPlan(id).exitAt;
        vm.warp(at - 1);
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.exit(id);
        vm.warp(at);
        vm.prank(alice);
        reg.exit(id);
    }

    function test_ActivateExactlyAtTheDeadline() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        uint64 at = reg.getPlan(id).activatesAt;
        assertEq(at, block.timestamp + COOL);
        vm.warp(at);
        reg.activate(id);
    }

    // ------------------------------------------------------------------ topUp

    function test_TopUp_AddsToReserve_SoldAtPace() public {
        uint256 id = _live(alice, 5e18, PACE);
        assertEq(reg.onSale(id), 5e18);
        vm.prank(alice);
        reg.topUp(id, 95e18);
        assertEq(reg.getPlan(id).amount, 100e18);
        assertEq(reg.remaining(id), 100e18);
        _nextEpoch();
        reg.rollover(k);
        assertEq(reg.onSale(id), PACE, "the topped-up plan still sells one day of pace at a time");
    }

    function test_TopUp_PendingPlan() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        vm.prank(alice);
        reg.topUp(id, 2e18);
        assertEq(reg.remaining(id), 3e18);
    }

    function test_TopUp_Reverts() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        vm.prank(bob);
        vm.expectRevert(PlanRegistry.NotPlanOwner.selector);
        reg.topUp(id, 1e18);
        vm.startPrank(alice);
        vm.expectRevert(PlanRegistry.ZeroAmount.selector);
        reg.topUp(id, 0);
        reg.noticeExit(id);
        vm.expectRevert(PlanRegistry.ExitNoticeGiven.selector);
        reg.topUp(id, 1e18);
        vm.stopPrank();
        _wait(COOL);
        vm.prank(alice);
        reg.exit(id);
        vm.prank(alice);
        vm.expectRevert(PlanRegistry.WrongStatus.selector);
        reg.topUp(id, 1e18);
    }

    // ------------------------------------------------------------------ limits

    function test_MaxActivePlans() public {
        uint256 n = reg.MAX_ACTIVE();
        uint256[] memory ids = new uint256[](n + 1);
        for (uint256 i; i <= n; i++) {
            ids[i] = _create(alice, k, 1e18, PACE, 0, alicePay);
        }
        _wait(COOL);
        for (uint256 i; i < n; i++) {
            reg.activate(ids[i]);
        }
        vm.expectRevert(PlanRegistry.TooManyActivePlans.selector);
        reg.activate(ids[n]);
        _exit(alice, ids[0]); // frees a slot
        reg.activate(ids[n]);
        assertEq(reg.activePlans(pid).length, n);
    }

    function test_RolloverWithAllSlotsFull() public {
        uint256 n = reg.MAX_ACTIVE();
        for (uint256 i; i < n; i++) {
            _create(alice, k, 1e18, PACE, 0, alicePay);
        }
        _wait(COOL);
        for (uint256 i = 1; i <= n; i++) {
            reg.activate(i);
        }
        _nextEpoch();
        uint256 g = gasleft();
        reg.rollover(k);
        uint256 used = g - gasleft();
        emit log_named_uint("rollover gas with 32 plans", used);
        assertLt(used, 10_000_000, "fits comfortably in a block");
        (uint256 inv,,,) = hook.books(pid);
        assertEq(inv, n * 1e18, "each plan offers all it has (less than one day of pace)");
    }

    // ------------------------------------------------------------------ min price: raises, amendments, sit-outs

    function test_RaiseMinPrice_OnPendingPlan() public {
        uint256 id = _create(alice, k, 1e18, PACE, 0, alicePay);
        uint160 p = TickMath.getSqrtPriceAtTick(-30);
        vm.prank(alice);
        reg.raiseMinPrice(id, p);
        assertEq(reg.getPlan(id).terms.minSqrtPriceX96, p);
        assertEq(reg.getPlan(id).activatesAt, block.timestamp + COOL, "no restart for a raise");
    }

    function test_RaiseMinPrice_LiftsAWaitingLowerAmendment() public {
        uint256 id = _live(alice, 100e18, PACE);
        vm.prank(alice);
        reg.amend(id, _t(alicePay, PACE, TickMath.getSqrtPriceAtTick(-80))); // waiting, minimum at -80
        uint160 raised = TickMath.getSqrtPriceAtTick(-30);
        vm.prank(alice);
        reg.raiseMinPrice(id, raised);
        assertEq(reg.getPlan(id).nextTerms.minSqrtPriceX96, raised, "the waiting terms can't undercut the raise");
    }

    function test_RaiseMinPrice_KeepsAWaitingHigherAmendment() public {
        uint256 id = _live(alice, 100e18, PACE);
        uint160 higher = TickMath.getSqrtPriceAtTick(-10);
        vm.prank(alice);
        reg.amend(id, _t(alicePay, PACE, higher));
        vm.prank(alice);
        reg.raiseMinPrice(id, TickMath.getSqrtPriceAtTick(-30));
        assertEq(reg.getPlan(id).nextTerms.minSqrtPriceX96, higher);
    }

    function test_RaiseMinPrice_SameValueIsAllowed() public {
        uint256 id = _live(alice, 100e18, PACE);
        uint160 p = TickMath.getSqrtPriceAtTick(-30);
        vm.startPrank(alice);
        reg.raiseMinPrice(id, p);
        reg.raiseMinPrice(id, p);
        vm.expectRevert(PlanRegistry.NotARaise.selector);
        reg.raiseMinPrice(id, 0); // "no minimum" is the lowest
        vm.stopPrank();
    }

    function test_DueAmendment_CountsAtRolloverWithoutApplyTerms() public {
        uint256 id = _live(alice, 100e18, PACE);
        uint160 p = TickMath.getSqrtPriceAtTick(-40);
        vm.prank(alice);
        reg.amend(id, _t(alicePay, PACE, p));
        _wait(COOL);
        _nextEpoch();
        reg.rollover(k); // nobody called applyTerms; rollover applies due terms itself
        assertEq(reg.getPlan(id).terms.minSqrtPriceX96, p);
        assertEq(reg.poolFloor(pid), p);
    }

    function test_SitsOutWhileAboveMarket_ThenSellsWhenMarketRises() public {
        uint256 id = _create(alice, k, 100e18, PACE, TickMath.getSqrtPriceAtTick(30), alicePay);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(k);
        assertEq(reg.onSale(id), 0, "minimum above the market: sits out");
        _buy(k, true, -5e20); // organic buying lifts the price above the minimum
        (, int24 tick,,) = manager.getSlot0(pid);
        assertGt(tick, 30);
        _nextEpoch();
        reg.rollover(k);
        assertEq(reg.onSale(id), PACE, "market above the minimum: on sale");
    }

    // ------------------------------------------------------------------ payouts

    function test_PayoutChange_TakesEffectAfterCoolingOff() public {
        uint256 id = _live(alice, 100e18, PACE);
        address newPay = makeAddr("newPayout");
        vm.prank(alice);
        reg.amend(id, _t(newPay, PACE, 0));
        _buy(k, true, -2e18);
        reg.claim(id);
        assertGt(currency1.balanceOf(alicePay), 0, "old payout during the cooling-off");
        assertEq(currency1.balanceOf(newPay), 0);
        _wait(COOL);
        _buy(k, true, -2e18);
        reg.claim(id);
        assertGt(currency1.balanceOf(newPay), 0, "new payout once in force");
    }

    function test_ClaimByAnyone_PaysThePayoutNotTheCaller() public {
        uint256 id = _live(alice, 100e18, PACE);
        _buy(k, true, -2e18);
        address stranger = makeAddr("stranger");
        uint256 before = currency1.balanceOf(stranger);
        vm.prank(stranger);
        uint256 paid = reg.claim(id);
        assertGt(paid, 0);
        assertEq(currency1.balanceOf(stranger), before);
        assertEq(currency1.balanceOf(alicePay), paid);
    }

    function test_ClaimTwice_SecondPaysNothing() public {
        uint256 id = _live(alice, 100e18, PACE);
        _buy(k, true, -2e18);
        assertGt(reg.claim(id), 0);
        assertEq(reg.claim(id), 0);
    }

    function test_ProceedsCreditedAtRollover_StillClaimableLater() public {
        uint256 id = _live(alice, 100e18, PACE);
        _buy(k, true, -2e18);
        uint256 owed = reg.claimable(id);
        _nextEpoch();
        reg.rollover(k);
        _nextEpoch();
        reg.rollover(k);
        assertEq(reg.claimable(id), owed, "carried in `owed` across rollovers");
        assertEq(reg.claim(id), owed);
    }

    // ------------------------------------------------------------------ exits in every state

    function test_Exit_TrancheSoldOut_ReturnsReserveOnly() public {
        reg.setPoolParams(k, _rcfg(true, 10_000), 0);
        uint256 id = _live(alice, 100e18, PACE);
        _buy(k, true, -50e18); // sells the whole tranche
        assertEq(reg.onSale(id), 0);
        uint256 before = currency0.balanceOf(alice);
        _exit(alice, id);
        assertEq(currency0.balanceOf(alice) - before, 90e18);
    }

    function test_Exit_FullySold_ReturnsNothing_PaysProceeds() public {
        reg.setPoolParams(k, _rcfg(true, 10_000), 0);
        uint256 id = _live(alice, PACE, PACE);
        _buy(k, true, -50e18);
        assertEq(reg.remaining(id), 0);
        uint256 owed = reg.claimable(id);
        uint256 before = currency0.balanceOf(alice);
        _exit(alice, id);
        assertEq(currency0.balanceOf(alice), before, "nothing left to return");
        assertEq(currency1.balanceOf(alicePay), owed);
    }

    function test_Exit_ActiveButNeverRolled_ReturnsEverything() public {
        uint256 id = _create(alice, k, 100e18, PACE, 0, alicePay);
        _wait(COOL);
        reg.activate(id);
        uint256 before = currency0.balanceOf(alice);
        _exit(alice, id);
        assertEq(currency0.balanceOf(alice) - before, 100e18);
    }

    // ------------------------------------------------------------------ rollover shapes

    function test_Rollover_NoPlans() public {
        _nextEpoch();
        reg.rollover(k);
        (uint256 inv,,,) = hook.books(pid);
        assertEq(inv, 0);
    }

    function test_Rollover_OnlyPendingPlans() public {
        _create(alice, k, 100e18, PACE, 0, alicePay);
        _nextEpoch();
        reg.rollover(k);
        (uint256 inv,,,) = hook.books(pid);
        assertEq(inv, 0);
    }

    function test_Rollover_AllowedInTheRegistrationEpoch() public {
        reg.rollover(k); // first rollover may run in the epoch the pool was registered
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        reg.rollover(k);
    }

    function test_Rollover_AfterManyMissedEpochs_RecordsAtMost28() public {
        for (uint256 i; i < 100; i++) {
            _nextEpoch();
        }
        uint256 g = gasleft();
        reg.rollover(k);
        emit log_named_uint("rollover gas after 100 missed epochs", g - gasleft());
        (, uint256 n) = reg.volumeAverage(pid);
        assertEq(n, 28);
    }

    function test_VolumeRing_AveragesExactlyTheLast28Epochs() public {
        reg.setPoolParams(k, _rcfg(true, 5000), 5000);
        uint64 first = hook.epochOf(block.timestamp);
        for (uint256 i; i < 35; i++) {
            _nextEpoch();
            reg.rollover(k);
            _buy(k, true, -int256((i + 1) * 1e16)); // a different size each epoch
        }
        _nextEpoch();
        reg.rollover(k);
        uint64 e = hook.epochOf(block.timestamp);
        uint256 sum;
        for (uint64 ep = e - 28; ep < e; ep++) {
            sum += hook.organicBuyVolume(pid, ep);
        }
        (uint256 avg, uint256 n) = reg.volumeAverage(pid);
        assertEq(n, 28);
        assertEq(avg, sum / 28, "ring holds exactly the last 28 epochs");
        assertGt(e - first, 28);
    }

    function test_VolumeCap_ScalesTranchesProRata() public {
        uint256 a = _create(alice, k, 1_000e18, 10e18, 0, alicePay);
        uint256 b = _create(bob, k, 1_000e18, 30e18, 0, alicePay);
        _wait(COOL);
        reg.activate(a);
        reg.activate(b);
        _nextEpoch();
        reg.rollover(k);
        _buy(k, true, -20e18); // organic volume, partly filled
        reg.setPoolParams(k, _rcfg(true, 5000), 1000); // cap: 10% of average organic volume
        _nextEpoch();
        reg.rollover(k);
        (uint256 avg,) = reg.volumeAverage(pid);
        uint256 cap = avg * 1000 / 10_000;
        assertLt(cap, 40e18, "cap binds");
        assertApproxEqAbs(reg.onSale(a) + reg.onSale(b), cap, 2, "tranches add up to the cap");
        assertApproxEqAbs(reg.onSale(a) * 3, reg.onSale(b), 3, "scaled down together, 1:3 kept");
    }

    function test_VolumeCap_100Percent_AndPaceStillBinds() public {
        reg.setPoolParams(k, _rcfg(true, 5000), 10_000);
        uint256 id = _create(alice, k, 1_000e18, PACE, 0, alicePay);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(k);
        _buy(k, true, -500e18); // huge organic volume
        _nextEpoch();
        reg.rollover(k);
        assertEq(reg.onSale(id), PACE, "the volume cap is loose, the pace binds");
    }

    // ------------------------------------------------------------------ other pool shapes

    function test_TokenIsCurrency1Pool_FullFlow() public {
        PoolKey memory p = _deepPool(3000, 30);
        reg.registerPool(p, _rcfg(false, 5000), 0);
        reg.setInsider(p, alice, true);
        _fund(alice, currency1);
        // For TOKEN = currency1 a lower sqrtPrice is a higher TOKEN price.
        uint256 cheapMin = _create(alice, p, 100e18, PACE, TickMath.getSqrtPriceAtTick(20), alicePay); // below market
        uint256 dearMin = _create(alice, p, 100e18, PACE, TickMath.getSqrtPriceAtTick(-20), alicePay); // above market
        _wait(COOL);
        reg.activate(cheapMin);
        reg.activate(dearMin);
        _nextEpoch();
        reg.rollover(p);
        assertEq(reg.onSale(cheapMin), PACE);
        assertEq(reg.onSale(dearMin), 0, "asks above the market: sits out");
        assertEq(reg.poolFloor(p.toId()), TickMath.getSqrtPriceAtTick(20));
        _buy(p, false, -2e18); // buy TOKEN1 with currency0
        assertLt(reg.remaining(cheapMin), 100e18);
        reg.claim(cheapMin);
        assertGt(currency0.balanceOf(alicePay), 0, "paid in currency0");
    }

    function test_ShorterEpochs_TrancheIsPaceForThatLength() public {
        CooldownHook h2 = CooldownHook(_deployHook("CooldownHook.sol:CooldownHook", 0x5555, 1 hours));
        PlanRegistry r2 = new PlanRegistry(h2, COOL, address(this));
        h2.transferOwnership(address(r2));
        (PoolKey memory p,) = initPool(currency0, currency1, IHooks(address(h2)), 3000, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            p, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e22, salt: 0}), ZERO_BYTES
        );
        r2.registerPool(p, _rcfg(true, 5000), 0);
        r2.setInsider(p, alice, true);
        vm.prank(alice);
        MockERC20(Currency.unwrap(currency0)).approve(address(r2), type(uint256).max);
        vm.prank(alice);
        uint256 id = r2.createPlan(p, 100e18, 0, _t(alicePay, 24e18, 0)); // 24 per day = 1 per hour
        _wait(COOL);
        r2.activate(id);
        _nextEpoch(); // one day ahead: also a new hour
        r2.rollover(p);
        assertEq(r2.onSale(id), 1e18);
        assertEq(r2.epochLength(), 1 hours);
    }

    // ------------------------------------------------------------------ native ETH quote and re-entry

    function _ethPool() internal returns (PoolKey memory p) {
        (p,) = initPool(CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity{value: 1000 ether}(
            p, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e21, salt: 0}), ZERO_BYTES
        );
        hook.increaseObservationCardinalityNext(20, p.toId());
        reg.registerPool(p, _rcfg(false, 5000), 0);
        reg.setInsider(p, alice, true);
        _fund(alice, currency1);
    }

    function test_NativeQuote_ProceedsPaidInEth() public {
        PoolKey memory p = _ethPool();
        address payable pay = payable(makeAddr("ethPayout"));
        uint256 id = _create(alice, p, 100e18, PACE, 0, pay);
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(p);
        swap(p, true, -1e18, ZERO_BYTES); // pay ETH for TOKEN1
        uint256 paid = reg.claim(id);
        assertGt(paid, 0);
        assertEq(pay.balance, paid);
    }

    function test_NativeQuote_PayoutCannotReenter() public {
        PoolKey memory p = _ethPool();
        ReentrantPayout bad = new ReentrantPayout();
        uint256 id = _create(alice, p, 100e18, PACE, 0, address(bad));
        _wait(COOL);
        reg.activate(id);
        _nextEpoch();
        reg.rollover(p);
        swap(p, true, -1e18, ZERO_BYTES);
        bad.arm(reg, id);
        vm.expectRevert(); // the re-entrant claim hits the guard, so the payout's receive reverts
        reg.claim(id);
        assertGt(reg.claimable(id), 0, "nothing was paid out");
    }

    // ------------------------------------------------------------------ pace holds over many epochs (fuzz)

    function testFuzz_NeverSellsFasterThanPace(uint8 epochs, uint64 buySize, uint96 pace) public {
        reg.setPoolParams(k, _rcfg(true, 10_000), 0); // buys drain whatever is on sale
        uint256 n = bound(epochs, 1, 8);
        uint128 p = uint128(bound(pace, 1e15, 50e18));
        uint256 id = _create(alice, k, 1_000e18, p, 0, alicePay);
        _wait(COOL);
        reg.activate(id);
        for (uint256 i; i < n; i++) {
            _nextEpoch();
            reg.rollover(k);
            uint256 before = reg.remaining(id);
            _buy(k, true, -int256(bound(buySize, 1e12, 100e18)));
            _buy(k, true, -int256(bound(buySize, 1e12, 100e18)));
            assertLe(before - reg.remaining(id), p, "sold no more than one day of pace this epoch");
        }
    }

    function test_DeclaredAllocation_IsStored() public {
        vm.prank(alice);
        uint256 id = reg.createPlan(k, 1e18, 25e18, _t(alicePay, PACE, 0));
        assertEq(reg.getPlan(id).declaredAllocation, 25e18);
        assertEq(reg.getPlan(id).amount, 1e18);
    }
}
