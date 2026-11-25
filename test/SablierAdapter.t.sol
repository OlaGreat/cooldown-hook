// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {PlanRegistry} from "../src/PlanRegistry.sol";
import {SablierAdapter} from "../src/SablierAdapter.sol";
import {ISablierLockupMinimal} from "../src/interfaces/ISablierLockupMinimal.sol";
import {CooldownFixture} from "./utils/CooldownFixture.sol";
import {MockLockup} from "./utils/MockLockup.sol";

contract SablierAdapterTest is CooldownFixture {
    PlanRegistry reg;
    SablierAdapter adapter;
    MockLockup lockup;
    PoolKey k; // TOKEN = currency0

    uint64 constant COOL = 3 days;
    uint256 constant FEE = 0.001 ether;
    uint128 constant TOTAL = 1_000e18; // vests linearly over 100 days: 10e18 a day
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address alicePay = makeAddr("alicePayout");
    address stranger = makeAddr("stranger");

    function setUp() public {
        _setUpManagerAndHook();
        reg = new PlanRegistry(hook, COOL, address(this));
        hook.transferOwnership(address(reg));
        (k,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e22, salt: 0}), ZERO_BYTES
        );
        hook.increaseObservationCardinalityNext(20, k.toId());
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = 5000;
        reg.registerPool(k, c, 0);

        lockup = new MockLockup();
        lockup.setMinFee(FEE);
        adapter = new SablierAdapter(ISablierLockupMinimal(address(lockup)), reg);
        reg.setInsider(k, address(adapter), true); // the adapter creates the plans
        reg.setInsider(k, alice, true);
        MockERC20(Currency.unwrap(currency0)).approve(address(lockup), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(lockup), type(uint256).max);
        vm.deal(alice, 1 ether);
        vm.deal(bob, 1 ether);
        vm.deal(stranger, 1 ether);
    }

    // ------------------------------------------------------------------ helpers

    function _stream(address recipient, bool cancelable, bool transferable) internal returns (uint256) {
        return lockup.create(
            recipient,
            IERC20(Currency.unwrap(currency0)),
            TOTAL,
            uint40(block.timestamp),
            100 days,
            cancelable,
            transferable
        );
    }

    function _terms(uint128 pace) internal view returns (PlanRegistry.Terms memory) {
        return PlanRegistry.Terms({maxPerDay: pace, minSqrtPriceX96: 0, payout: alicePay});
    }

    function _enroll(address who, uint256 id) internal {
        vm.startPrank(who);
        if (lockup.ownerOf(id) == who) lockup.approve(address(adapter), id);
        adapter.enroll{value: FEE}(id, k, 4_000e18, _terms(10e18));
        vm.stopPrank();
    }

    function _wait(uint256 s) internal {
        vm.warp(block.timestamp + s);
        vm.roll(block.number + 1);
    }

    function _plan(uint256 id) internal view returns (uint256) {
        return adapter.getEnrollment(id).planId;
    }

    function _bal0(address a) internal view returns (uint256) {
        return currency0.balanceOf(a);
    }

    // ------------------------------------------------------------------ getting in

    function test_Enroll_TransferMode_VestedTokensGoIntoAPlan() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days); // 100e18 vested
        _enroll(alice, id);
        assertEq(lockup.ownerOf(id), address(adapter), "the adapter holds the stream");
        uint256 planId = _plan(id);
        assertGt(planId, 0);
        PlanRegistry.Plan memory p = reg.getPlan(planId);
        assertEq(p.owner, address(adapter));
        assertEq(p.amount, 100e18);
        assertEq(p.declaredAllocation, 4_000e18);
        assertEq(p.terms.payout, alicePay);
        assertEq(uint8(p.status), uint8(PlanRegistry.Status.Pending), "the plan still waits out the cooling-off");
        assertEq(_bal0(alice), 0, "nothing reached the insider's wallet");
        assertEq(lockup.feesCollected(), FEE, "Sablier's fee paid");
    }

    function test_Enroll_RejectsCancelableStream_UntilRenounced() public {
        uint256 id = _stream(alice, true, true);
        vm.startPrank(alice);
        lockup.approve(address(adapter), id);
        vm.expectRevert(SablierAdapter.StreamIsCancelable.selector);
        adapter.enroll{value: FEE}(id, k, 0, _terms(10e18));
        vm.stopPrank();
        lockup.renounce(id); // the team (stream sender) gives up the right to cancel
        _enroll(alice, id);
        assertEq(lockup.ownerOf(id), address(adapter));
    }

    function test_AfterEnroll_TeamCannotCancel() public {
        uint256 id = _stream(alice, false, true);
        _enroll(alice, id);
        vm.expectRevert(MockLockup.NotCancelable.selector);
        lockup.cancel(id);
    }

    function test_AfterEnroll_InsiderCannotWithdrawFromTheStream() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        _wait(10 days);
        vm.prank(alice);
        vm.expectRevert(MockLockup.WithdrawalAddressNotRecipient.selector);
        lockup.withdraw{value: FEE}(id, alice, 1e18);
    }

    function test_Enroll_TransferMode_RejectsNonTransferable() public {
        uint256 id = _stream(alice, false, false);
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.StreamNotTransferable.selector);
        adapter.enroll{value: FEE}(id, k, 0, _terms(10e18));
    }

    function test_DirectMode_NonTransferableStream() public {
        uint256 id = _stream(address(adapter), false, false); // the team streams straight to the adapter
        vm.prank(stranger);
        vm.expectRevert(SablierAdapter.NotSender.selector);
        adapter.assignBeneficiary(id, stranger);

        adapter.assignBeneficiary(id, alice); // this test contract is the stream's sender
        vm.expectRevert(SablierAdapter.AlreadyAssigned.selector);
        adapter.assignBeneficiary(id, bob);

        reg.setInsider(k, bob, true);
        vm.prank(bob);
        vm.expectRevert(SablierAdapter.NotStreamOwner.selector);
        adapter.enroll(id, k, 0, _terms(10e18));

        _wait(10 days);
        _enroll(alice, id);
        assertEq(reg.getPlan(_plan(id)).amount, 100e18);
    }

    function test_AssignBeneficiary_OnlyForStreamsTheAdapterHolds() public {
        uint256 id = _stream(alice, false, true);
        vm.expectRevert(SablierAdapter.NotStreamOwner.selector);
        adapter.assignBeneficiary(id, alice);
        uint256 id2 = _stream(address(adapter), false, false);
        vm.expectRevert(SablierAdapter.BadTerms.selector);
        adapter.assignBeneficiary(id2, address(0));
    }

    function test_Enroll_RejectsAStreamOfAnotherToken() public {
        uint256 id = lockup.create(
            alice, IERC20(Currency.unwrap(currency1)), TOTAL, uint40(block.timestamp), 100 days, false, true
        );
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.WrongToken.selector);
        adapter.enroll(id, k, 0, _terms(10e18));
    }

    function test_Enroll_RejectsUnapprovedBeneficiary() public {
        uint256 id = _stream(bob, false, true); // bob isn't an approved insider
        vm.prank(bob);
        vm.expectRevert(SablierAdapter.NotApprovedInsider.selector);
        adapter.enroll(id, k, 0, _terms(10e18));
    }

    function test_Enroll_SomeoneElsesStream() public {
        uint256 id = _stream(alice, false, true);
        reg.setInsider(k, bob, true);
        vm.prank(bob);
        vm.expectRevert(SablierAdapter.NotStreamOwner.selector);
        adapter.enroll(id, k, 0, _terms(10e18));
    }

    function test_Enroll_Twice() public {
        uint256 id = _stream(alice, false, true);
        _enroll(alice, id);
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.enroll(id, k, 0, _terms(10e18));
    }

    function test_Enroll_DepletedStream() public {
        uint256 id = _stream(alice, false, true);
        _wait(101 days);
        vm.prank(alice);
        lockup.withdraw{value: FEE}(id, alice, TOTAL);
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.StreamIsDepleted.selector);
        adapter.enroll(id, k, 0, _terms(10e18));
    }

    function test_Enroll_UnconfiguredPool() public {
        uint256 id = _stream(alice, false, true);
        (PoolKey memory other,) = initPool(currency0, currency1, IHooks(address(hook)), 500, 10, SQRT_PRICE_1_1);
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.PoolNotConfigured.selector);
        adapter.enroll(id, other, 0, _terms(10e18));
    }

    function test_Enroll_BadTerms() public {
        uint256 id = _stream(alice, false, true);
        vm.startPrank(alice);
        vm.expectRevert(SablierAdapter.BadTerms.selector);
        adapter.enroll(id, k, 0, PlanRegistry.Terms({maxPerDay: 0, minSqrtPriceX96: 0, payout: alicePay}));
        vm.expectRevert(SablierAdapter.BadTerms.selector);
        adapter.enroll(id, k, 0, PlanRegistry.Terms({maxPerDay: 1, minSqrtPriceX96: 0, payout: address(0)}));
        vm.stopPrank();
    }

    function test_Enroll_FailsIfTheAdapterIsntAnApprovedInsider() public {
        reg.setInsider(k, address(adapter), false);
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        vm.startPrank(alice);
        lockup.approve(address(adapter), id);
        vm.expectRevert(PlanRegistry.NotApprovedInsider.selector);
        adapter.enroll{value: FEE}(id, k, 0, _terms(10e18));
        vm.stopPrank();
    }

    function test_SafeTransferToTheAdapter_Reverts() public {
        // The adapter has no onERC721Received on purpose: an NFT can only come in through enroll.
        uint256 id = _stream(alice, false, true);
        vm.prank(alice);
        vm.expectRevert();
        lockup.safeTransferFrom(alice, address(adapter), id);
    }

    // ------------------------------------------------------------------ pulling vested tokens

    function test_Pull_AnyoneTopsUpThePlan() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        _wait(10 days);
        vm.prank(stranger);
        uint256 got = adapter.pull{value: FEE}(id);
        assertEq(got, 100e18);
        assertEq(reg.getPlan(_plan(id)).amount, 200e18);
        assertEq(reg.remaining(_plan(id)), 200e18);
    }

    function test_Pull_FeeTooLow() public {
        uint256 id = _stream(alice, false, true);
        _enroll(alice, id);
        _wait(1 days);
        vm.prank(stranger);
        vm.expectRevert(SablierAdapter.FeeTooLow.selector);
        adapter.pull{value: FEE - 1}(id);
    }

    function test_Pull_ExcessFeeRefunded() public {
        uint256 id = _stream(alice, false, true);
        _enroll(alice, id);
        _wait(1 days);
        uint256 before = stranger.balance;
        vm.prank(stranger);
        adapter.pull{value: 0.5 ether}(id);
        assertEq(before - stranger.balance, FEE, "only the exact fee was spent");
    }

    function test_Pull_NothingVested_NoOpAndRefund() public {
        uint256 id = lockup.create(
            alice, IERC20(Currency.unwrap(currency0)), TOTAL, uint40(block.timestamp + 30 days), 100 days, false, true
        );
        _enroll(alice, id);
        assertEq(_plan(id), 0, "no plan until something vests");
        uint256 before = stranger.balance;
        vm.prank(stranger);
        assertEq(adapter.pull{value: FEE}(id), 0);
        assertEq(stranger.balance, before, "fee refunded when nothing was withdrawn");
    }

    function test_FirstPullCreatesThePlan_CoolingOffStartsThen() public {
        uint256 id = lockup.create(
            alice, IERC20(Currency.unwrap(currency0)), TOTAL, uint40(block.timestamp + 30 days), 100 days, false, true
        );
        _enroll(alice, id);
        _wait(40 days);
        adapter.pull{value: FEE}(id);
        uint256 planId = _plan(id);
        assertGt(planId, 0);
        assertEq(reg.getPlan(planId).amount, 100e18);
        assertEq(reg.getPlan(planId).activatesAt, block.timestamp + COOL);
    }

    function test_Pull_UnknownStream() public {
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.pull(42);
    }

    // ------------------------------------------------------------------ full lifecycle

    function test_FullFlow_SellsIntoBuysAndPaysTheInsider() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        uint256 planId = _plan(id);
        _wait(COOL);
        reg.activate(planId);
        vm.warp((block.timestamp / EPOCH + 1) * EPOCH);
        vm.roll(block.number + 1);
        reg.rollover(k);
        assertEq(reg.onSale(planId), 10e18, "one day of pace on sale");
        _buyK(k, true, -2e18);
        reg.claim(planId);
        assertGt(currency1.balanceOf(alicePay), 0, "insider paid in the quote currency");
        assertLt(reg.remaining(planId), 100e18);
    }

    function test_Exit_TransferMode_ReturnsTokensHeldAndTheStream() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        vm.prank(alice);
        adapter.noticeExit(id);
        _wait(1 days);
        adapter.pull{value: FEE}(id); // vests during the notice: held, not added to the plan
        assertEq(adapter.getEnrollment(id).held, 10e18);
        assertEq(reg.getPlan(_plan(id)).amount, 100e18);

        vm.prank(alice);
        vm.expectRevert(PlanRegistry.TooEarly.selector);
        adapter.exit(id);

        _wait(COOL);
        vm.prank(alice);
        adapter.exit(id);
        assertEq(_bal0(alice), 110e18, "plan tokens + held tokens");
        assertEq(lockup.ownerOf(id), alice, "stream handed back");
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.pull{value: FEE}(id);
    }

    function test_Exit_DirectNonTransferable_KeepsForwardingVesting() public {
        uint256 id = _stream(address(adapter), false, false);
        adapter.assignBeneficiary(id, alice);
        _wait(10 days);
        _enroll(alice, id);
        vm.prank(alice);
        adapter.noticeExit(id);
        _wait(COOL);
        vm.prank(alice);
        adapter.exit(id);
        assertEq(_bal0(alice), 100e18);
        assertEq(lockup.ownerOf(id), address(adapter), "a non-transferable stream can't be handed back");
        _wait(10 days);
        adapter.pull{value: FEE}(id);
        assertEq(_bal0(alice), 100e18 + 130e18, "later vesting goes straight to the insider");
    }

    function test_Exit_BeforeAnyPlanExists() public {
        uint256 id = lockup.create(
            alice, IERC20(Currency.unwrap(currency0)), TOTAL, uint40(block.timestamp + 30 days), 100 days, false, true
        );
        _enroll(alice, id);
        vm.prank(alice);
        adapter.noticeExit(id);
        vm.prank(alice);
        vm.expectRevert(SablierAdapter.TooEarly.selector);
        adapter.exit(id);
        _wait(COOL);
        vm.prank(alice);
        adapter.exit(id);
        assertEq(lockup.ownerOf(id), alice);
    }

    function test_WrongStates() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        vm.startPrank(alice);
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.exit(id); // no notice yet
        adapter.noticeExit(id);
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.noticeExit(id);
        vm.expectRevert(SablierAdapter.WrongState.selector);
        adapter.amend(id, _terms(5e18));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ the beneficiary's controls

    function test_OnlyTheBeneficiary() public {
        uint256 id = _stream(alice, false, true);
        _enroll(alice, id);
        vm.startPrank(bob);
        vm.expectRevert(SablierAdapter.NotBeneficiary.selector);
        adapter.amend(id, _terms(5e18));
        vm.expectRevert(SablierAdapter.NotBeneficiary.selector);
        adapter.raiseMinPrice(id, 1);
        vm.expectRevert(SablierAdapter.NotBeneficiary.selector);
        adapter.noticeExit(id);
        vm.expectRevert(SablierAdapter.NotBeneficiary.selector);
        adapter.exit(id);
        vm.stopPrank();
    }

    function test_Amend_BeforeThePlanExists_SetsItsTerms() public {
        uint256 id = lockup.create(
            alice, IERC20(Currency.unwrap(currency0)), TOTAL, uint40(block.timestamp + 30 days), 100 days, false, true
        );
        _enroll(alice, id);
        vm.prank(alice);
        adapter.amend(id, _terms(3e18));
        _wait(40 days);
        adapter.pull{value: FEE}(id);
        assertEq(reg.getPlan(_plan(id)).terms.maxPerDay, 3e18);
    }

    function test_Amend_WithAPlan_WaitsOutTheCoolingOff() public {
        uint256 id = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, id);
        uint256 planId = _plan(id);
        _wait(COOL);
        reg.activate(planId);
        vm.prank(alice);
        adapter.amend(id, _terms(50e18));
        assertEq(reg.currentTerms(planId).maxPerDay, 10e18, "old pace still in force");
        assertEq(reg.getPlan(planId).nextTerms.maxPerDay, 50e18);
    }

    function test_RaiseMinPrice_WithAndWithoutAPlan() public {
        uint256 later = lockup.create(
            alice, IERC20(Currency.unwrap(currency0)), TOTAL, uint40(block.timestamp + 30 days), 100 days, false, true
        );
        _enroll(alice, later);
        uint160 p = TickMath.getSqrtPriceAtTick(-20);
        vm.prank(alice);
        adapter.raiseMinPrice(later, p);
        assertEq(adapter.getEnrollment(later).terms.minSqrtPriceX96, p);

        uint256 now_ = _stream(alice, false, true);
        _wait(10 days);
        _enroll(alice, now_);
        vm.prank(alice);
        adapter.raiseMinPrice(now_, p);
        assertEq(reg.getPlan(_plan(now_)).terms.minSqrtPriceX96, p);
    }

    // ------------------------------------------------------------------ conservation (fuzz)

    function testFuzz_EveryVestedTokenEndsUpWithTheInsider(uint32 t1, uint32 t2, uint32 t3) public {
        // With no buys, everything that vests (through enrollment, pulls, the notice, exit) reaches the insider.
        uint256 id = _stream(alice, false, true);
        _wait(bound(t1, 0, 120 days));
        _enroll(alice, id);
        _wait(bound(t2, 0, 50 days));
        adapter.pull{value: FEE}(id);
        vm.prank(alice);
        adapter.noticeExit(id);
        _wait(bound(t3, COOL, 60 days));
        adapter.pull{value: FEE}(id);
        vm.prank(alice);
        adapter.exit(id);
        (,, uint128 deposited, uint128 withdrawn,,,,,,,) = lockup.streams(id);
        assertEq(_bal0(alice), withdrawn, "insider got every withdrawn token");
        assertLe(withdrawn, deposited);
        assertEq(_bal0(address(adapter)), 0, "nothing stuck in the adapter");
        assertEq(_bal0(address(reg)), 0, "nothing stuck in the registry");
    }
}
