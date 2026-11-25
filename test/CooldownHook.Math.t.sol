// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {CooldownFixture} from "./utils/CooldownFixture.sol";

/// @dev Exposes the hook's internal pricing math.
contract CooldownHookHarness is CooldownHook {
    constructor(IPoolManager pm, int24 d, uint64 e, address o) CooldownHook(pm, d, e, o) {}

    function tokensFor(uint256 q, uint160 p, bool t0) external pure returns (uint256) {
        return _tokensFor(q, p, t0);
    }

    function quoteFor(uint256 t, uint160 p, bool t0) external pure returns (uint256) {
        return _quoteFor(t, p, t0);
    }

    function squared(uint160 s) external pure returns (uint256) {
        return _squared(s);
    }
}

/// @notice Pricing math over the whole v4 price range, including prices whose sqrtPrice needs more than 128 bits.
contract CooldownMathTest is CooldownFixture {
    CooldownHookHarness h;
    uint256 constant MAX_AMOUNT = uint256(uint128(type(int128).max));

    function setUp() public {
        deployFreshManagerAndRouters();
        h = CooldownHookHarness(_deployHook("CooldownHook.Math.t.sol:CooldownHookHarness", 0x7777, EPOCH));
    }

    function _price(uint160 p) internal pure returns (uint160) {
        return uint160(bound(p, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
    }

    /// @dev Exact answers where sqrtPrice² fits in 256 bits: TOKEN0 per quote = q·2^192/s², TOKEN1 = q·s²/2^192.
    function testFuzz_ExactWhereSqrtPriceFits128Bits(uint256 q, uint160 p) public view {
        q = bound(q, 0, MAX_AMOUNT);
        p = uint160(bound(p, TickMath.MIN_SQRT_PRICE, type(uint128).max));
        uint256 sq = uint256(p) * p;
        assertEq(h.tokensFor(q, p, true), FullMath.mulDiv(q, 1 << 192, sq));
        assertEq(h.tokensFor(q, p, false), FullMath.mulDiv(q, sq, 1 << 192));
        assertEq(h.quoteFor(q, p, true), FullMath.mulDivRoundingUp(q, sq, 1 << 192));
        assertEq(h.quoteFor(q, p, false), FullMath.mulDivRoundingUp(q, 1 << 192, sq));
    }

    /// @dev The buyer never gets more TOKEN than they paid for: buying back what you got costs no more than q.
    function testFuzz_NeverOverDelivers(uint256 q, uint160 p, bool t0) public view {
        q = bound(q, 0, MAX_AMOUNT);
        p = _price(p);
        uint256 t = h.tokensFor(q, p, t0);
        assertLe(h.quoteFor(t, p, t0), q);
    }

    /// @dev ...and never gets less than the most they could pay for: one more TOKEN would cost more than q.
    function testFuzz_NeverUnderDeliversByAWholeToken(uint256 q, uint160 p, bool t0) public view {
        q = bound(q, 0, MAX_AMOUNT);
        p = _price(p);
        uint256 t = h.tokensFor(q, p, t0);
        assertGt(h.quoteFor(t + 1, p, t0), q);
    }

    /// @dev The insider is never short-changed: what they are paid covers the TOKEN at the exact price.
    function testFuzz_PaymentCoversTheTokens(uint256 t, uint160 p, bool t0) public view {
        t = bound(t, 0, MAX_AMOUNT);
        p = _price(p);
        uint256 q = h.quoteFor(t, p, t0);
        assertGe(h.tokensFor(q, p, t0), t, "the payment buys back at least what was sold");
    }

    function testFuzz_MonotonicInAmount(uint256 a, uint256 b, uint160 p, bool t0) public view {
        a = bound(a, 0, MAX_AMOUNT);
        b = bound(b, a, MAX_AMOUNT);
        p = _price(p);
        assertLe(h.tokensFor(a, p, t0), h.tokensFor(b, p, t0));
        assertLe(h.quoteFor(a, p, t0), h.quoteFor(b, p, t0));
    }

    function testFuzz_MonotonicInPrice(uint256 q, uint160 p1, uint160 p2) public view {
        q = bound(q, 0, MAX_AMOUNT);
        p1 = _price(p1);
        p2 = uint160(bound(p2, p1, TickMath.MAX_SQRT_PRICE - 1));
        // A higher pool price makes TOKEN0 dearer and TOKEN1 cheaper.
        assertGe(h.tokensFor(q, p1, true), h.tokensFor(q, p2, true));
        assertLe(h.tokensFor(q, p1, false), h.tokensFor(q, p2, false));
    }

    function test_ZeroIn_ZeroOut() public view {
        assertEq(h.tokensFor(0, TickMath.MAX_SQRT_PRICE - 1, true), 0);
        assertEq(h.quoteFor(0, TickMath.MIN_SQRT_PRICE, false), 0);
    }

    function test_PriceOne() public view {
        uint160 one = uint160(1 << 96);
        assertEq(h.tokensFor(12345, one, true), 12345);
        assertEq(h.tokensFor(12345, one, false), 12345);
        assertEq(h.quoteFor(12345, one, true), 12345);
        assertEq(h.quoteFor(12345, one, false), 12345);
    }

    function test_PriceFour() public view {
        uint160 two = uint160(2 << 96); // sqrtPrice 2 → price 4 currency1 per currency0
        assertEq(h.tokensFor(400, two, true), 100, "TOKEN0 costs 4");
        assertEq(h.tokensFor(100, two, false), 400, "TOKEN1 costs 1/4");
        assertEq(h.quoteFor(100, two, true), 400);
        assertEq(h.quoteFor(400, two, false), 100);
        assertEq(h.quoteFor(1, two, false), 1, "rounded up: the insider never sells for nothing");
    }

    function test_SquaredNeverOverflowsWithMaxPremium() public view {
        uint256 s = h.squared(TickMath.MAX_SQRT_PRICE);
        // _fillPrice multiplies this by (10_000 + maxPremiumBps); maxPremiumBps is a uint16.
        assertLt(s, type(uint256).max / (10_000 + uint256(type(uint16).max)));
    }

    function test_ExtremePrices_LargestAmounts_DoNotRevert() public view {
        uint160[2] memory ps = [TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1];
        for (uint256 i; i < 2; i++) {
            h.tokensFor(MAX_AMOUNT, ps[i], true);
            h.tokensFor(MAX_AMOUNT, ps[i], false);
            h.quoteFor(MAX_AMOUNT, ps[i], true);
            h.quoteFor(MAX_AMOUNT, ps[i], false);
        }
    }
}
