// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHookEvents} from "@openzeppelin/uniswap-hooks/interfaces/IHookEvents.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {CooldownFixture} from "./utils/CooldownFixture.sol";

/// @notice L9 (LPs keep their fee income on filled volume) and L15 (donate with no in-range liquidity).
contract CooldownLpFeeTest is CooldownFixture, IHookEvents {
    using StateLibrary for IPoolManager;

    PoolKey k0; // TOKEN = currency0, 0.30% fee, liquidity in range
    uint128 constant INV = 100e18;

    function setUp() public {
        _setUpManagerAndHook();
        k0 = _pool(3000, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        hook.deposit(k0, INV);
        _age();
    }

    function _full(PoolKey memory k, bool tokenIs0) internal {
        CooldownHook.PoolConfig memory c = _cfg(tokenIs0);
        c.fillBps = 10_000;
        hook.setPoolConfig(k, c);
    }

    /// @dev LP fees earned in the quote currency, from fee growth (fee growth × liquidity / 2^128).
    function _lpFees(PoolKey memory k, bool quoteIs1, uint256 fgBefore) internal view returns (uint256) {
        (uint256 g0, uint256 g1) = manager.getFeeGrowthGlobals(k.toId());
        uint256 g = quoteIs1 ? g1 : g0;
        return FullMath.mulDiv(g - fgBefore, manager.getLiquidity(k.toId()), FixedPoint128.Q128);
    }

    function _fg(PoolKey memory k, bool quoteIs1) internal view returns (uint256) {
        (uint256 g0, uint256 g1) = manager.getFeeGrowthGlobals(k.toId());
        return quoteIs1 ? g1 : g0;
    }

    function test_FullFill_DonationIsExactlyTheLpFeePart() public {
        _full(k0, true);
        PoolId id = k0.toId();
        uint128 liq = manager.getLiquidity(id);
        uint256 fg = _fg(k0, true);
        uint256 x = 1e15;

        _buyK(k0, true, -int256(x));

        uint256 donation = x * 3000 / 1e6; // the whole buy was filled, so pay = x
        assertEq(hook.lpFeesDonated(id), donation, "donated = 0.30% of the payment");
        assertEq(_fg(k0, true) - fg, FullMath.mulDiv(donation, FixedPoint128.Q128, liq), "fee growth = donation");
        (, uint128 proceeds) = _book(k0);
        assertEq(proceeds, x - donation, "insider keeps the rest");
    }

    function test_LpCollectsTheDonation() public {
        _full(k0, true);
        uint256 x = 1e15;
        _buyK(k0, true, -int256(x));
        // Poke the position (liquidityDelta = 0) to collect its fees.
        BalanceDelta fees = modifyLiquidityRouter.modifyLiquidity(
            k0, ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 0, salt: 0}), ZERO_BYTES
        );
        assertEq(fees.amount0(), 0);
        assertApproxEqAbs(uint256(int256(fees.amount1())), x * 3000 / 1e6, 1, "LP received the fee on the fill");
    }

    function testFuzz_LpsEarnTheSameFeeRateWithOrWithoutFills_ExactIn(uint256 x, uint16 fillBps) public {
        x = bound(x, 1e9, 5e15);
        fillBps = uint16(bound(fillBps, 0, 10_000));
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = fillBps;
        hook.setPoolConfig(k0, c);

        uint256 snap = vm.snapshotState();
        uint256 fg = _fg(k0, true);
        _buyK(k0, true, -int256(x));
        uint256 withFills = _lpFees(k0, true, fg);
        vm.revertToState(snap);
        c.enabled = false;
        hook.setPoolConfig(k0, c);
        fg = _fg(k0, true);
        _buyK(k0, true, -int256(x));
        uint256 withoutFills = _lpFees(k0, true, fg);

        // Same payment, same 0.30% to LPs (a few wei of rounding between AMM and donation).
        assertApproxEqAbs(withFills, withoutFills, 3);
        assertApproxEqAbs(withFills, x * 3000 / 1e6, 3);
    }

    function testFuzz_LpsEarnTheFeeRateOnWhatTheBuyerPays_ExactOut(uint256 y, uint16 fillBps) public {
        y = bound(y, 1e9, 5e15);
        fillBps = uint16(bound(fillBps, 0, 10_000));
        CooldownHook.PoolConfig memory c = _cfg(true);
        c.fillBps = fillBps;
        hook.setPoolConfig(k0, c);
        uint256 fg = _fg(k0, true);
        BalanceDelta d = _buyK(k0, true, int256(y));
        uint256 paid = uint256(-_amt(d, false));
        // The AMM charges its fee on its input and the hook donates the fee part of the fill: 0.30% of the total.
        assertApproxEqRel(_lpFees(k0, true, fg), paid * 3000 / 1e6, 0.0001e18);
    }

    function test_NoLiquidityInRange_BuyStillWorks_PlanKeepsTheFee() public {
        // Liquidity only above the current price: none in range at the moment of the fill (L15).
        PoolKey memory k = _pool(3000, 120, SQRT_PRICE_1_1, 600, 1200, 1e18, true);
        hook.deposit(k, INV);
        _age();
        assertEq(manager.getLiquidity(k.toId()), 0);
        uint256 x = 1e15;
        _buyK(k, true, -int256(x)); // must not revert
        (uint128 inv, uint128 proceeds) = _book(k);
        assertLt(inv, INV, "filled");
        assertEq(hook.lpFeesDonated(k.toId()), 0, "nothing donated");
        assertEq(proceeds, x * 3000 / 10_000, "plan keeps the whole fill payment");
    }

    function test_Donation_WhenTokenIsCurrency1() public {
        PoolKey memory k = _pool(3000, 30, SQRT_PRICE_1_1, -120, 120, 1e18, false);
        hook.deposit(k, INV);
        _age();
        uint256 fg = _fg(k, false);
        _buyK(k, false, -1e15);
        uint256 donation = 3e14 * 3000 / 1e6;
        assertEq(hook.lpFeesDonated(k.toId()), donation);
        // The AMM part's fees are also in currency0, so check the donation is included.
        assertGe(_lpFees(k, false, fg) + 1, donation + 7e14 * 3000 / 1e6);
    }

    function test_Donation_WithNativeEthQuote() public {
        (PoolKey memory k,) =
            initPool(CurrencyLibrary.ADDRESS_ZERO, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity{value: 1 ether}(k, LIQUIDITY_PARAMS, ZERO_BYTES);
        hook.increaseObservationCardinalityNext(20, k.toId());
        hook.setPoolConfig(k, _cfg(false));
        hook.deposit(k, INV);
        _age();
        swap(k, true, -1e15, ZERO_BYTES); // pay ETH, receive TOKEN1
        uint256 donation = 3e14 * 3000 / 1e6;
        assertEq(hook.lpFeesDonated(k.toId()), donation);
        (, uint128 proceeds) = _book(k);
        assertEq(proceeds, 3e14 - donation);
        assertEq(manager.balanceOf(address(hook), 0), proceeds, "hook holds exactly the plan's ETH, as claims");
        assertEq(address(hook).balance, 0);
    }

    function test_ZeroFeePool_NothingToDonate() public {
        PoolKey memory k = _pool(0, 10, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        hook.deposit(k, INV);
        _age();
        _buyK(k, true, -1e15);
        assertEq(hook.lpFeesDonated(k.toId()), 0);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(proceeds, 3e14);
        assertEq(INV - inv, 3e14, "fee 0: one TOKEN per quote at price 1.0");
    }

    function test_HighFeePool_DonatesTenPercent() public {
        PoolKey memory k = _pool(100_000, 200, SQRT_PRICE_1_1, -2000, 2000, 1e18, true);
        hook.deposit(k, INV);
        _age();
        _buyK(k, true, -1e15);
        uint256 donation = 3e14 * 100_000 / 1e6;
        assertEq(hook.lpFeesDonated(k.toId()), donation);
        (uint128 inv, uint128 proceeds) = _book(k);
        assertEq(proceeds, 3e14 - donation);
        assertEq(INV - inv, 3e14 * 900_000 / 1e6, "buyer gets 90% of the fill's value, like the AMM's first unit");
    }

    function test_DynamicFeePool_UsesTheCurrentFee() public {
        // A dynamic-fee pool starts with an LP fee of 0 until something sets it; this hook doesn't.
        PoolKey memory k = _pool(LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, SQRT_PRICE_1_1, -120, 120, 1e18, true);
        hook.deposit(k, INV);
        _age();
        (,,, uint24 lpFee) = manager.getSlot0(k.toId());
        assertEq(lpFee, 0);
        _buyK(k, true, -1e15);
        assertEq(hook.lpFeesDonated(k.toId()), 0);
        (, uint128 proceeds) = _book(k);
        assertEq(proceeds, 3e14);
    }

    function test_HookSwapEvent_ReportsTheDonation() public {
        uint256 gross = 3e14;
        uint256 tokens = gross * 997_000 / 1e6;
        uint256 donation = gross * 3000 / 1e6;
        vm.expectEmit(true, true, false, true, address(hook));
        emit HookSwap(
            PoolId.unwrap(k0.toId()),
            address(swapRouter),
            -int128(int256(tokens)),
            int128(int256(gross)),
            0,
            uint128(donation)
        );
        _buyK(k0, true, -1e15);
    }

    function test_HookSwapEvent_ReportsZeroWhenNothingDonated() public {
        PoolKey memory k = _pool(3000, 120, SQRT_PRICE_1_1, 600, 1200, 1e18, true);
        hook.deposit(k, INV);
        _age();
        uint256 gross = 3e14;
        vm.expectEmit(true, true, false, true, address(hook));
        emit HookSwap(
            PoolId.unwrap(k.toId()),
            address(swapRouter),
            -int128(int256(gross * 997_000 / 1e6)),
            int128(int256(gross)),
            0,
            0
        );
        _buyK(k, true, -1e15);
    }

    function test_DonationsAccumulateAcrossFills() public {
        _buyK(k0, true, -1e15);
        _buyK(k0, true, -2e15);
        vm.roll(block.number + 1);
        _buyK(k0, true, -3e15);
        uint256 expected = (3e14 + 6e14 + 9e14) * 3000 / 1e6;
        assertApproxEqAbs(hook.lpFeesDonated(k0.toId()), expected, 3);
    }
}
