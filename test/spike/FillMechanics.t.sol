// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// SPIKE (Nov 20): throwaway tests that pin down how Uniswap v4 behaves for the Cooldown fill mechanics.
// Built on OpenZeppelin uniswap-hooks (MIT): BaseHook, CurrencySettler.
// Uses Uniswap v4-core test utilities (Deployers).
//
// Questions answered here (see docs/COOLDOWN.md, Q3):
//   1. Sign conventions of BeforeSwapDelta for exact-in and exact-out buys, for TOKEN = currency0 and currency1.
//   2. Whether the pool's Swap event includes or excludes the hook's fill.
//   3. Full fill (hook fills 100%) and overfill behaviour.
//   4. Whether a hook can call PoolManager.donate() from inside beforeSwap/afterSwap, and whether LPs receive it.
//   5. What happens to donate() when the pool has no in-range liquidity.

import {Test, Vm} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice Minimal test hook: fills `fillBps` of every buy from its own TOKEN balance at a fixed price,
///         and optionally donates part of the payment to in-range LPs.
contract SpikeFillHook is BaseHook {
    using CurrencySettler for Currency;
    using StateLibrary for IPoolManager;

    enum DonateAt {
        None,
        BeforeSwap,
        AfterSwap
    }

    bool public immutable tokenIsCurrency0;
    uint256 public fillBps; // share of each buy the hook fills (10_000 = 100%)
    uint256 public priceWad; // payment currency per 1 TOKEN (1e18 = 1.0)
    uint256 public donatePips; // donation as a share of the hook's payment (1e6 = 100%)
    DonateAt public donateAt;
    bool public skipDonateIfNoLiquidity;

    uint256 internal pendingDonation; // carried from beforeSwap to afterSwap

    constructor(IPoolManager pm, bool _tokenIsCurrency0) BaseHook(pm) {
        tokenIsCurrency0 = _tokenIsCurrency0;
        priceWad = 1e18;
    }

    function configure(uint256 _fillBps, uint256 _priceWad, uint256 _donatePips, DonateAt _donateAt, bool _skip)
        external
    {
        fillBps = _fillBps;
        priceWad = _priceWad;
        donatePips = _donatePips;
        donateAt = _donateAt;
        skipDonateIfNoLiquidity = _skip;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeSwap = true;
        p.afterSwap = true;
        p.beforeSwapReturnDelta = true;
    }

    function _currencies(PoolKey calldata key) internal view returns (Currency token, Currency payment) {
        return tokenIsCurrency0 ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        bool isBuy = tokenIsCurrency0 ? !params.zeroForOne : params.zeroForOne;
        if (!isBuy || fillBps == 0) return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        (Currency token, Currency payment) = _currencies(key);
        uint256 pay;
        uint256 tokensOut;
        BeforeSwapDelta delta;

        if (params.amountSpecified < 0) {
            // Exact input: specified currency = payment (what the buyer pays in).
            uint256 x = uint256(-params.amountSpecified);
            pay = x * fillBps / 10_000;
            tokensOut = FullMath.mulDiv(pay, 1e18, priceWad);
            // Hook is owed `pay` of the specified currency, owes `tokensOut` of the unspecified.
            delta = toBeforeSwapDelta(int128(int256(pay)), -int128(int256(tokensOut)));
        } else {
            // Exact output: specified currency = TOKEN (what the buyer receives).
            uint256 y = uint256(params.amountSpecified);
            tokensOut = y * fillBps / 10_000;
            pay = FullMath.mulDivRoundingUp(tokensOut, priceWad, 1e18);
            // Hook owes `tokensOut` of the specified currency, is owed `pay` of the unspecified.
            delta = toBeforeSwapDelta(-int128(int256(tokensOut)), int128(int256(pay)));
        }

        uint256 donation = donateAt == DonateAt.None ? 0 : pay * donatePips / 1e6;

        // Settle our side with the PoolManager: put TOKEN in, take payment out (minus any donation).
        token.settle(poolManager, address(this), tokensOut, false);
        payment.take(poolManager, address(this), pay - donation, false);

        if (donateAt == DonateAt.BeforeSwap) _donate(key, payment, donation);
        else if (donateAt == DonateAt.AfterSwap) pendingDonation = donation;

        return (this.beforeSwap.selector, delta, 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        uint256 d = pendingDonation;
        if (d != 0) {
            pendingDonation = 0;
            (, Currency payment) = _currencies(key);
            _donate(key, payment, d);
        }
        return (this.afterSwap.selector, 0);
    }

    function _donate(PoolKey calldata key, Currency payment, uint256 amount) internal {
        if (amount == 0) return;
        if (skipDonateIfNoLiquidity && poolManager.getLiquidity(key.toId()) == 0) {
            payment.take(poolManager, address(this), amount, false); // keep it instead of reverting
            return;
        }
        (uint256 a0, uint256 a1) = payment == key.currency0 ? (amount, uint256(0)) : (uint256(0), amount);
        poolManager.donate(key, a0, a1, "");
    }
}

contract FillMechanicsSpikeTest is Test, Deployers {
    using StateLibrary for IPoolManager;

    SpikeFillHook hook0; // TOKEN = currency0
    SpikeFillHook hook1; // TOKEN = currency1
    PoolKey key0;
    PoolKey key1;

    uint256 constant PRICE = 1.1e18; // hook sells at 1.1 payment per TOKEN (pool starts at 1.0)

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        uint160 flags = uint160(Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG);
        address a0 = address(flags ^ (uint160(0x4444) << 144));
        address a1 = address(flags ^ (uint160(0x5555) << 144));
        deployCodeTo("FillMechanics.t.sol:SpikeFillHook", abi.encode(manager, true), a0);
        deployCodeTo("FillMechanics.t.sol:SpikeFillHook", abi.encode(manager, false), a1);
        hook0 = SpikeFillHook(a0);
        hook1 = SpikeFillHook(a1);

        // Give each hook TOKEN inventory to sell.
        IERC20Minimal(Currency.unwrap(currency0)).transfer(a0, 1e21);
        IERC20Minimal(Currency.unwrap(currency1)).transfer(a1, 1e21);

        (key0,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(a0), 3000, SQRT_PRICE_1_1);
        (key1,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(a1), 3000, SQRT_PRICE_1_1);
    }

    // ---------- helpers ----------

    struct Side {
        PoolKey key;
        SpikeFillHook hook;
        Currency token;
        Currency payment;
        bool tokenIsC0;
    }

    function _side(bool tokenIsC0) internal view returns (Side memory s) {
        s.tokenIsC0 = tokenIsC0;
        s.key = tokenIsC0 ? key0 : key1;
        s.hook = tokenIsC0 ? hook0 : hook1;
        (s.token, s.payment) = tokenIsC0 ? (currency0, currency1) : (currency1, currency0);
    }

    /// @dev Buy TOKEN: pay `payment`, receive `token`. zeroForOne = true when payment is currency0.
    function _buy(Side memory s, int256 amountSpecified) internal returns (BalanceDelta) {
        return swap(s.key, !s.tokenIsC0, amountSpecified, ZERO_BYTES);
    }

    function _sell(Side memory s, int256 amountSpecified) internal returns (BalanceDelta) {
        return swap(s.key, s.tokenIsC0, amountSpecified, ZERO_BYTES);
    }

    function _amt(BalanceDelta d, Currency c, Side memory s) internal pure returns (int256) {
        return (c == s.key.currency0) ? int256(d.amount0()) : int256(d.amount1());
    }

    /// @dev Reads the (single) Swap event from the recorded logs: these are the AMM's own amounts.
    function _ammAmounts(Side memory s) internal view returns (int256 ammToken, int256 ammPayment) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(manager) && logs[i].topics[0] == IPoolManager.Swap.selector) {
                (int128 a0, int128 a1,,,,) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
                (ammToken, ammPayment) = s.tokenIsC0 ? (int256(a0), int256(a1)) : (int256(a1), int256(a0));
                found++;
            }
        }
        assertEq(found, 1, "exactly one Swap event");
    }

    // ---------- 1 & 2: signs + what the Swap event shows ----------

    function _exactInBuyPartial(bool tokenIsC0) internal {
        Side memory s = _side(tokenIsC0);
        s.hook.configure(4000, PRICE, 0, SpikeFillHook.DonateAt.None, false);

        uint256 x = 1e15;
        uint256 pay = x * 4000 / 10_000; // 4e14
        uint256 tokensOut = FullMath.mulDiv(pay, 1e18, PRICE);

        uint256 hookTok = s.token.balanceOf(address(s.hook));
        uint256 hookPay = s.payment.balanceOf(address(s.hook));
        uint256 meTok = s.token.balanceOfSelf();
        uint256 mePay = s.payment.balanceOfSelf();

        vm.recordLogs();
        BalanceDelta d = _buy(s, -int256(x));
        (int256 ammTok, int256 ammPay) = _ammAmounts(s);

        // Swap event (swapper-side signs: negative = paid in): the AMM only got the remainder (x - pay).
        // It does NOT include the hook's fill.
        assertEq(ammPay, -int256(x - pay), "AMM payment = remainder only");
        assertGt(ammTok, 0, "AMM gave TOKEN");

        // Swapper delta = AMM delta - hook delta.
        assertEq(_amt(d, s.payment, s), -int256(x), "buyer paid exactly x");
        assertEq(_amt(d, s.token, s), ammTok + int256(tokensOut), "buyer got AMM out + hook fill");

        // Real balances moved to match.
        assertEq(mePay - s.payment.balanceOfSelf(), x);
        assertEq(s.token.balanceOfSelf() - meTok, uint256(ammTok) + tokensOut);
        assertEq(hookTok - s.token.balanceOf(address(s.hook)), tokensOut, "hook sold tokensOut");
        assertEq(s.payment.balanceOf(address(s.hook)) - hookPay, pay, "hook received pay");
    }

    function test_ExactInBuy_Partial_TokenIsC0() public {
        _exactInBuyPartial(true);
    }

    function test_ExactInBuy_Partial_TokenIsC1() public {
        _exactInBuyPartial(false);
    }

    function _exactOutBuyPartial(bool tokenIsC0) internal {
        Side memory s = _side(tokenIsC0);
        s.hook.configure(4000, PRICE, 0, SpikeFillHook.DonateAt.None, false);

        uint256 y = 1e15;
        uint256 tokensOut = y * 4000 / 10_000; // 4e14
        uint256 pay = FullMath.mulDivRoundingUp(tokensOut, PRICE, 1e18); // 4.4e14

        uint256 hookTok = s.token.balanceOf(address(s.hook));
        uint256 hookPay = s.payment.balanceOf(address(s.hook));

        vm.recordLogs();
        BalanceDelta d = _buy(s, int256(y));
        (int256 ammTok, int256 ammPay) = _ammAmounts(s);

        assertEq(ammTok, int256(y - tokensOut), "AMM delivered only the remainder");
        assertLt(ammPay, 0, "AMM was paid");

        assertEq(_amt(d, s.token, s), int256(y), "buyer got exactly y");
        assertEq(_amt(d, s.payment, s), ammPay - int256(pay), "buyer paid AMM in + hook price");

        assertEq(hookTok - s.token.balanceOf(address(s.hook)), tokensOut);
        assertEq(s.payment.balanceOf(address(s.hook)) - hookPay, pay);
    }

    function test_ExactOutBuy_Partial_TokenIsC0() public {
        _exactOutBuyPartial(true);
    }

    function test_ExactOutBuy_Partial_TokenIsC1() public {
        _exactOutBuyPartial(false);
    }

    // ---------- 3: full fill and overfill ----------

    function test_FullFill_AMMUntouched() public {
        Side memory s = _side(true);
        s.hook.configure(10_000, PRICE, 0, SpikeFillHook.DonateAt.None, false);
        (uint160 pBefore,,,) = manager.getSlot0(s.key.toId());

        vm.recordLogs();
        BalanceDelta d = _buy(s, -1e15);
        (int256 ammTok, int256 ammPay) = _ammAmounts(s);

        (uint160 pAfter,,,) = manager.getSlot0(s.key.toId());
        assertEq(pAfter, pBefore, "pool price unchanged");
        assertEq(ammTok, 0, "Swap event shows 0 (hook fill invisible)");
        assertEq(ammPay, 0);
        assertEq(_amt(d, s.payment, s), -1e15);
        assertEq(_amt(d, s.token, s), int256(FullMath.mulDiv(1e15, 1e18, PRICE)));
    }

    function test_Overfill_ExactIn_Reverts() public {
        Side memory s = _side(true);
        s.hook.configure(10_001, PRICE, 0, SpikeFillHook.DonateAt.None, false);
        vm.expectRevert(Hooks.HookDeltaExceedsSwapAmount.selector);
        _buy(s, -1e15);
    }

    function test_Overfill_ExactOut_Reverts() public {
        Side memory s = _side(false);
        s.hook.configure(10_001, PRICE, 0, SpikeFillHook.DonateAt.None, false);
        vm.expectRevert(Hooks.HookDeltaExceedsSwapAmount.selector);
        _buy(s, 1e15);
    }

    function test_Sell_NotFilled() public {
        Side memory s = _side(true);
        s.hook.configure(5000, PRICE, 0, SpikeFillHook.DonateAt.None, false);
        uint256 hookTok = s.token.balanceOf(address(s.hook));

        vm.recordLogs();
        BalanceDelta d = _sell(s, -1e15);
        (int256 ammTok, int256 ammPay) = _ammAmounts(s);

        assertEq(_amt(d, s.token, s), ammTok, "seller delta == AMM delta");
        assertEq(_amt(d, s.payment, s), ammPay);
        assertEq(s.token.balanceOf(address(s.hook)), hookTok, "hook untouched");
    }

    // ---------- 4: donate from inside the swap ----------

    function test_DonateInBeforeSwap_ReachesLPs() public {
        Side memory s = _side(true);
        // Full fill so ALL fee growth in this swap comes from the donation.
        s.hook.configure(10_000, PRICE, 3000, SpikeFillHook.DonateAt.BeforeSwap, false);
        PoolId id = s.key.toId();
        uint128 liq = manager.getLiquidity(id);
        (, uint256 fg1Before) = manager.getFeeGrowthGlobals(id);
        uint256 hookPay = s.payment.balanceOf(address(s.hook));

        uint256 x = 1e15;
        uint256 donation = x * 3000 / 1e6; // 3e12
        _buy(s, -int256(x));

        (, uint256 fg1After) = manager.getFeeGrowthGlobals(id);
        assertEq(fg1After - fg1Before, FullMath.mulDiv(donation, FixedPoint128.Q128, liq), "fee growth == donation");
        assertEq(s.payment.balanceOf(address(s.hook)) - hookPay, x - donation, "hook kept pay - donation");

        // The LP collects it: poke the position (liquidityDelta = 0) and read the fees paid out.
        BalanceDelta fees = modifyLiquidityRouter.modifyLiquidity(
            s.key, ModifyLiquidityParams({tickLower: -120, tickUpper: 120, liquidityDelta: 0, salt: 0}), ZERO_BYTES
        );
        assertEq(fees.amount0(), 0);
        assertApproxEqAbs(int256(fees.amount1()), int256(donation), 1, "LP received the donation (<=1 wei rounding)");
    }

    function test_DonateInAfterSwap_PartialFill() public {
        Side memory s = _side(false); // TOKEN = c1, payment = c0
        PoolId id = s.key.toId();

        uint256 snap = vm.snapshotState();
        s.hook.configure(4000, PRICE, 3000, SpikeFillHook.DonateAt.None, false);
        _buy(s, -1e15);
        (uint256 fgNoDonate,) = manager.getFeeGrowthGlobals(id);
        vm.revertToState(snap);

        s.hook.configure(4000, PRICE, 3000, SpikeFillHook.DonateAt.AfterSwap, false);
        uint256 hookPay = s.payment.balanceOf(address(s.hook));
        _buy(s, -1e15);
        (uint256 fgDonate,) = manager.getFeeGrowthGlobals(id);

        uint256 pay = 1e15 * 4000 / 10_000;
        uint256 donation = pay * 3000 / 1e6;
        uint128 liq = manager.getLiquidity(id);
        assertEq(fgDonate - fgNoDonate, FullMath.mulDiv(donation, FixedPoint128.Q128, liq), "extra growth == donation");
        assertEq(s.payment.balanceOf(address(s.hook)) - hookPay, pay - donation);
    }

    // ---------- 5: donate with no in-range liquidity ----------

    function _outOfRangePool() internal returns (Side memory s) {
        s = _side(true);
        // Same hook, different fee tier => different pool. Liquidity only ABOVE the current price.
        (s.key,) = initPool(currency0, currency1, IHooks(address(hook0)), 500, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            s.key, ModifyLiquidityParams({tickLower: 600, tickUpper: 1200, liquidityDelta: 1e18, salt: 0}), ZERO_BYTES
        );
        assertEq(manager.getLiquidity(s.key.toId()), 0, "no in-range liquidity");
    }

    function test_DonateWithNoInRangeLiquidity_RevertsWholeSwap() public {
        Side memory s = _outOfRangePool();
        s.hook.configure(10_000, PRICE, 3000, SpikeFillHook.DonateAt.BeforeSwap, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook0),
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(Pool.NoLiquidityToReceiveFees.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        _buy(s, -1e15);
    }

    function test_DonateWithNoInRangeLiquidity_GuardedSkip() public {
        Side memory s = _outOfRangePool();
        s.hook.configure(10_000, PRICE, 3000, SpikeFillHook.DonateAt.BeforeSwap, true);
        uint256 hookPay = s.payment.balanceOf(address(s.hook));
        BalanceDelta d = _buy(s, -1e15);
        assertEq(_amt(d, s.payment, s), -1e15);
        assertEq(s.payment.balanceOf(address(s.hook)) - hookPay, 1e15, "hook kept the whole payment");
    }
}
