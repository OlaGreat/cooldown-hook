// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Built on OpenZeppelin uniswap-hooks (MIT) — https://github.com/OpenZeppelin/uniswap-hooks
//   BaseHook, BaseOracleHook (v3-style TWAP oracle), CurrencySettler, IHookEvents.
import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {BaseOracleHook} from "@openzeppelin/uniswap-hooks/oracles/panoptic/BaseOracleHook.sol";
import {Oracle} from "@openzeppelin/uniswap-hooks/oracles/panoptic/libraries/Oracle.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {IHookEvents} from "@openzeppelin/uniswap-hooks/interfaces/IHookEvents.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @title CooldownHook
/// @notice Insider token unlocks sold only into incoming buys (inspired by Rule 144 volume limits and Rule 10b5-1
///         trading plans). When someone buys TOKEN, the hook fills part of the buy from inventory it holds; the rest
///         goes through the AMM as normal. Sells are never touched.
/// @dev This contract is the fill engine. Who may put inventory in or take it out (plans, cooling-off, exit notices)
///      is decided by the owner, which is meant to be the PlanRegistry. See docs/COOLDOWN.md.
///
///      Fill price, in the insider's favour: the best of spot, the TWAP over `twapWindow`, and the floor. The fill is
///      skipped when that price is more than `maxPremiumBps` above spot, so with `maxPremiumBps = 0` a buyer is only
///      ever filled at the AMM's own first-unit price (spot, plus the pool's LP fee): never worse than the AMM alone.
///      After a price drop (spot below TWAP), whether real or manipulated, nothing is filled until spot recovers.
contract CooldownHook is BaseOracleHook, IHookEvents, Ownable, IUnlockCallback {
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using Oracle for Oracle.Observation[65535];

    /// @param enabled Fills on/off for this pool.
    /// @param tokenIsCurrency0 Which side of the pool is TOKEN (the insider's token); the other side is the quote.
    /// @param fillBps Largest share of each buy filled from inventory (10_000 = 100%).
    /// @param maxPremiumBps Largest allowed fill price above spot, in basis points (0 = fill at spot only).
    /// @param twapWindow TWAP length in seconds. No fills until the oracle holds this much history.
    /// @param blockCap Largest amount of TOKEN sold from inventory per block.
    /// @param floorSqrtPriceX96 Insider's minimum price, as a pool sqrtPriceX96 (currency1 per currency0). 0 = none.
    struct PoolConfig {
        bool enabled;
        bool tokenIsCurrency0;
        uint16 fillBps;
        uint16 maxPremiumBps;
        uint32 twapWindow;
        uint128 blockCap;
        uint160 floorSqrtPriceX96;
    }

    /// @param inventory TOKEN held for sale.
    /// @param proceeds Quote currency earned by fills and not yet withdrawn (held as ERC-6909 claims in the PoolManager).
    /// @param lastFillBlock Block of the most recent fill (resets `filledThisBlock`).
    /// @param filledThisBlock TOKEN sold from inventory in `lastFillBlock`.
    struct PoolBook {
        uint128 inventory;
        uint128 proceeds;
        uint64 lastFillBlock;
        uint128 filledThisBlock;
    }

    mapping(PoolId => PoolConfig) public configs;
    mapping(PoolId => PoolBook) public books;
    /// @notice TOKEN bought through the AMM (not from inventory) per pool and epoch: the "organic" buy volume that
    ///         volume caps are based on. Measured in afterSwap, which only sees the AMM's part of a swap.
    mapping(PoolId => mapping(uint64 => uint256)) public organicBuyVolume;
    /// @notice Quote currency given to in-range LPs from fills (the LP-fee part of each fill), per pool.
    mapping(PoolId => uint256) public lpFeesDonated;

    /// @notice Length of an epoch in seconds (volume is recorded per epoch; plans get a new tranche each epoch).
    uint64 public immutable EPOCH_LENGTH;

    event PoolConfigured(PoolId indexed poolId, PoolConfig config);
    event InventoryDeposited(PoolId indexed poolId, uint256 amount);
    event InventoryWithdrawn(PoolId indexed poolId, address indexed to, uint256 amount);
    event ProceedsWithdrawn(PoolId indexed poolId, address indexed to, uint256 amount);

    error NotThisHook();
    error PoolNotInitializedYet();
    error BadConfig();
    error TokenMustBeERC20();
    error SideLocked();
    error FeeOnTransferToken();
    error InsufficientBalance();

    uint256 private constant BPS = 10_000;
    uint256 private constant PIPS = 1_000_000;
    uint256 private constant MAX_I128 = uint256(uint128(type(int128).max));

    /// @param _maxAbsTickDelta Largest tick move per observation for BaseOracleHook's truncated series (unused by
    ///        the fill logic, which reads the standard series; required by BaseOracleHook).
    /// @param _epochLength Epoch length in seconds (e.g. 1 day).
    constructor(IPoolManager _poolManager, int24 _maxAbsTickDelta, uint64 _epochLength, address _owner)
        BaseHook(_poolManager)
        BaseOracleHook(_maxAbsTickDelta)
        Ownable(_owner)
    {
        if (_epochLength == 0) revert BadConfig();
        EPOCH_LENGTH = _epochLength;
    }

    /// @notice The epoch a timestamp falls in.
    function epochOf(uint256 timestamp) public view returns (uint64) {
        return uint64(timestamp / EPOCH_LENGTH);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true, // start the oracle
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true, // record the oracle observation, then fill part of buys
            afterSwap: true, // organic buy volume
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true, // partial fill
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------ owner

    function setPoolConfig(PoolKey calldata key, PoolConfig calldata cfg) external onlyOwner {
        if (address(key.hooks) != address(this)) revert NotThisHook();
        PoolId id = key.toId();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
        if (sqrtPriceX96 == 0) revert PoolNotInitializedYet();
        if (cfg.fillBps > BPS || cfg.twapWindow == 0) revert BadConfig();
        if ((cfg.tokenIsCurrency0 ? key.currency0 : key.currency1).isAddressZero()) revert TokenMustBeERC20();
        if (books[id].inventory != 0 && configs[id].tokenIsCurrency0 != cfg.tokenIsCurrency0) revert SideLocked();
        configs[id] = cfg;
        emit PoolConfigured(id, cfg);
    }

    /// @notice Pull `amount` TOKEN from the owner into this pool's inventory.
    function deposit(PoolKey calldata key, uint128 amount) external onlyOwner {
        PoolId id = key.toId();
        PoolConfig memory cfg = configs[id];
        if (cfg.twapWindow == 0) revert BadConfig(); // not configured
        Currency token = cfg.tokenIsCurrency0 ? key.currency0 : key.currency1;
        uint256 before = token.balanceOfSelf();
        IERC20Minimal(Currency.unwrap(token)).transferFrom(msg.sender, address(this), amount);
        if (token.balanceOfSelf() - before != amount) revert FeeOnTransferToken();
        books[id].inventory += amount;
        emit InventoryDeposited(id, amount);
    }

    function withdrawInventory(PoolKey calldata key, address to, uint128 amount) external onlyOwner {
        PoolId id = key.toId();
        PoolBook storage b = books[id];
        if (amount > b.inventory) revert InsufficientBalance();
        b.inventory -= amount;
        (configs[id].tokenIsCurrency0 ? key.currency0 : key.currency1).transfer(to, amount);
        emit InventoryWithdrawn(id, to, amount);
    }

    function withdrawProceeds(PoolKey calldata key, address to, uint128 amount) external onlyOwner {
        PoolId id = key.toId();
        PoolBook storage b = books[id];
        if (amount > b.proceeds) revert InsufficientBalance();
        b.proceeds -= amount;
        Currency quote = configs[id].tokenIsCurrency0 ? key.currency1 : key.currency0;
        // Proceeds are held as ERC-6909 claims in the PoolManager: burn them and take the tokens out to `to`.
        poolManager.unlock(abi.encode(quote, to, amount));
        emit ProceedsWithdrawn(id, to, amount);
    }

    /// @dev Only reachable through `withdrawProceeds` (the PoolManager calls back the contract that unlocked it).
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Currency quote, address to, uint256 amount) = abi.decode(data, (Currency, address, uint256));
        poolManager.burn(address(this), quote.toId(), amount);
        poolManager.take(quote, to, amount);
        return "";
    }

    // ------------------------------------------------------------------ views

    /// @notice The price a buy in this block would be filled at, as a pool sqrtPriceX96, and whether a fill is allowed
    ///         at all (enabled, enough oracle history, within `maxPremiumBps` of spot). Ignores inventory and caps.
    function fillSqrtPrice(PoolKey calldata key) external view returns (uint160 sqrtPriceX96, bool ok) {
        PoolId id = key.toId();
        PoolConfig memory cfg = configs[id];
        if (!cfg.enabled) return (0, false);
        (uint160 spot, int24 tick,,) = poolManager.getSlot0(id);
        return _fillPrice(id, cfg, spot, tick);
    }

    /// @notice Time-weighted average tick over the last `window` seconds; ok = false if the oracle lacks the history.
    function twapTick(PoolKey calldata key, uint32 window) external view returns (int24, bool) {
        PoolId id = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(id);
        return _twapTick(id, window, tick);
    }

    // ------------------------------------------------------------------ swap path

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        // Record the oracle observation first: it holds the price from before this block's swaps.
        super._beforeSwap(sender, key, params, hookData);

        PoolId id = key.toId();
        PoolConfig memory cfg = configs[id];
        // A buy takes TOKEN out of the pool. TOKEN = currency0 → buy is oneForZero.
        bool isBuy = cfg.tokenIsCurrency0 != params.zeroForOne;
        if (!cfg.enabled || !isBuy) return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        (uint256 tokensOut, uint256 pay, uint256 lpFeePart) = _quoteFill(id, cfg, params);
        if (tokensOut == 0) return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);

        // L9: the LP-fee part of the payment goes to in-range LPs, as if the filled part had gone through the AMM.
        // With no liquidity in range, donate() would revert and kill the buy (L15), so the plan keeps it instead.
        uint256 donation = (lpFeePart != 0 && poolManager.getLiquidity(id) != 0) ? lpFeePart : 0;
        _book(id, tokensOut, pay - donation);
        if (donation != 0) lpFeesDonated[id] += donation;
        _settleFill(sender, key, cfg.tokenIsCurrency0, tokensOut, pay, donation);

        // Hook delta: positive = owed to the hook. Exact-in: specified = quote; exact-out: specified = TOKEN.
        return (
            this.beforeSwap.selector,
            params.amountSpecified < 0
                ? toBeforeSwapDelta(int128(int256(pay)), -int128(int256(tokensOut)))
                : toBeforeSwapDelta(-int128(int256(tokensOut)), int128(int256(pay))),
            0
        );
    }

    function _book(PoolId id, uint256 tokensOut, uint256 pay) private {
        PoolBook storage b = books[id];
        b.inventory -= uint128(tokensOut);
        b.proceeds += uint128(pay);
        if (b.lastFillBlock != block.number) {
            b.lastFillBlock = uint64(block.number);
            b.filledThisBlock = 0;
        }
        b.filledThisBlock += uint128(tokensOut);
    }

    /// @dev Put TOKEN into the PoolManager for the buyer, take the buyer's payment (less the LP donation, which is
    ///      donated to in-range LPs from the same payment), and report the fill: the pool's Swap event only shows
    ///      the AMM's part (OpenZeppelin IHookEvents convention: positive = into the hook).
    function _settleFill(
        address sender,
        PoolKey calldata key,
        bool tokenIs0,
        uint256 tokensOut,
        uint256 pay,
        uint256 donation
    ) private {
        (Currency token, Currency quote) = tokenIs0 ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        token.settle(poolManager, address(this), tokensOut, false);
        // Take the payment as ERC-6909 claims, not tokens: mid-swap the buyer hasn't paid yet, and a token
        // transfer would need the PoolManager to already hold that much of the quote currency.
        quote.take(poolManager, address(this), pay - donation, true);
        if (donation != 0) {
            if (tokenIs0) poolManager.donate(key, 0, donation, "");
            else poolManager.donate(key, donation, 0, "");
        }
        int128 t = int128(int256(tokensOut));
        int128 p = int128(int256(pay));
        bytes32 id = PoolId.unwrap(key.toId());
        if (tokenIs0) emit HookSwap(id, sender, -t, p, 0, uint128(donation));
        else emit HookSwap(id, sender, p, -t, uint128(donation), 0);
    }

    /// @dev `delta` here is the AMM's part only: v4 subtracts the hook's fill after this callback (Hooks.afterSwap).
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        bool tokenIs0 = configs[id].tokenIsCurrency0;
        if (configs[id].twapWindow != 0 && tokenIs0 != params.zeroForOne) {
            int128 out = tokenIs0 ? delta.amount0() : delta.amount1(); // TOKEN the buyer got from the AMM
            if (out > 0) organicBuyVolume[id][epochOf(block.timestamp)] += uint128(out);
        }
        return (this.afterSwap.selector, 0);
    }

    // ------------------------------------------------------------------ internals

    /// @dev Size and price of the fill for this buy. Returns zeros when there is nothing to fill.
    ///      `lpFeePart` is the part of `pay` that matches the LP fee the AMM would have charged.
    function _quoteFill(PoolId id, PoolConfig memory cfg, SwapParams calldata params)
        internal
        view
        returns (uint256 tokensOut, uint256 pay, uint256 lpFeePart)
    {
        uint160 price;
        uint24 lpFee;
        {
            (uint160 spot, int24 tick,, uint24 fee) = poolManager.getSlot0(id);
            bool ok;
            (price, ok) = _fillPrice(id, cfg, spot, tick);
            if (!ok || fee >= PIPS) return (0, 0, 0);
            lpFee = fee;
        }
        // Respect the buyer's own price limit: never fill at a price they ruled out.
        if (cfg.tokenIsCurrency0 ? price > params.sqrtPriceLimitX96 : price < params.sqrtPriceLimitX96) {
            return (0, 0, 0);
        }
        uint256 cap = _capLeft(id, cfg.blockCap);
        if (cap == 0) return (0, 0, 0);

        if (params.amountSpecified < 0) {
            // Exact input: the buyer names how much quote they pay.
            uint256 gross = uint256(-params.amountSpecified) * cfg.fillBps / BPS;
            tokensOut = _tokensFor(gross * (PIPS - lpFee) / PIPS, price, cfg.tokenIsCurrency0);
            if (tokensOut > cap) {
                tokensOut = cap;
                pay = FullMath.mulDivRoundingUp(_quoteFor(tokensOut, price, cfg.tokenIsCurrency0), PIPS, PIPS - lpFee);
                if (pay > gross) return (0, 0, 0); // only reachable through rounding on dust amounts
            } else {
                pay = gross;
            }
        } else {
            // Exact output: the buyer names how much TOKEN they receive.
            tokensOut = uint256(params.amountSpecified) * cfg.fillBps / BPS;
            if (tokensOut > cap) tokensOut = cap;
            pay = FullMath.mulDivRoundingUp(_quoteFor(tokensOut, price, cfg.tokenIsCurrency0), PIPS, PIPS - lpFee);
        }
        if (tokensOut == 0 || pay == 0 || pay > MAX_I128) return (0, 0, 0);
        lpFeePart = pay * lpFee / PIPS;
    }

    /// @dev TOKEN that can still be sold in this block: the smaller of the block cap left and the inventory.
    function _capLeft(PoolId id, uint256 blockCap) private view returns (uint256 cap) {
        PoolBook memory b = books[id];
        uint256 used = b.lastFillBlock == block.number ? b.filledThisBlock : 0;
        cap = blockCap > used ? blockCap - used : 0;
        if (b.inventory < cap) cap = b.inventory;
        if (cap > MAX_I128) cap = MAX_I128;
    }

    /// @dev The fill price: best for the insider of spot, TWAP and floor; ok = false if a fill isn't allowed.
    ///      Prices are pool sqrtPriceX96 (currency1 per currency0). TOKEN = currency0: higher is better for the
    ///      insider; TOKEN = currency1: lower is better.
    ///      The TWAP only has tick precision, so it counts only when the average tick is on the insider's side of
    ///      the current tick. Otherwise spot (which sits inside the current tick) is already at least as good.
    function _fillPrice(PoolId id, PoolConfig memory cfg, uint160 spot, int24 tick)
        internal
        view
        returns (uint160 price, bool ok)
    {
        (int24 avgTick, bool hasTwap) = _twapTick(id, cfg.twapWindow, tick);
        if (!hasTwap) return (0, false);
        price = spot;
        if (cfg.tokenIsCurrency0) {
            if (avgTick > tick) price = TickMath.getSqrtPriceAtTick(avgTick); // > spot
            if (cfg.floorSqrtPriceX96 > price) price = cfg.floorSqrtPriceX96;
            ok = _squared(price) * BPS <= _squared(spot) * (BPS + cfg.maxPremiumBps);
        } else {
            if (avgTick < tick) price = TickMath.getSqrtPriceAtTick(avgTick); // <= sqrt(tick) <= spot
            if (cfg.floorSqrtPriceX96 != 0 && cfg.floorSqrtPriceX96 < price) price = cfg.floorSqrtPriceX96;
            ok = _squared(spot) * BPS <= _squared(price) * (BPS + cfg.maxPremiumBps);
        }
    }

    /// @dev sqrtPriceX96² / 2^96 (price in Q96). At most ~2^226, so the bps multiplications above cannot overflow.
    function _squared(uint160 s) internal pure returns (uint256) {
        return FullMath.mulDiv(s, s, 1 << 96);
    }

    /// @dev Average tick over the last `window` seconds, rounded down (as Uniswap v3's OracleLibrary.consult).
    function _twapTick(PoolId id, uint32 window, int24 tick) internal view returns (int24, bool) {
        Oracle.Observation[65535] storage obs = observationsById[id];
        if (!obs[0].initialized || window == 0) return (0, false);
        ObservationState memory s = stateById[id];
        Oracle.Observation memory oldest = obs[(s.index + 1) % s.cardinality];
        if (!oldest.initialized) oldest = obs[0];
        uint32 nowTs = uint32(block.timestamp);
        if (nowTs - oldest.blockTimestamp < window) return (0, false); // not enough history yet
        (int56 cumNow,) = obs.observeSingle(nowTs, 0, tick, s.index, s.cardinality, MAX_ABS_TICK_DELTA);
        (int56 cumThen,) = obs.observeSingle(nowTs, window, tick, s.index, s.cardinality, MAX_ABS_TICK_DELTA);
        int56 diff = cumNow - cumThen;
        int56 w = int56(uint56(window));
        int24 avg = int24(diff / w);
        if (diff < 0 && diff % w != 0) avg--;
        return (avg, true);
    }

    /// @dev Pool price as ratio / scale = currency1 per currency0. Exact when sqrtPrice fits in 128 bits; otherwise
    ///      scaled down by 2^64 with the rounding direction the caller asks for (as v3's OracleLibrary.getQuoteAtTick).
    function _ratio(uint160 s, bool roundUp) internal pure returns (uint256 ratio, uint256 scale) {
        if (s <= type(uint128).max) return (uint256(s) * s, 1 << 192);
        ratio = roundUp ? FullMath.mulDivRoundingUp(s, s, 1 << 64) : FullMath.mulDiv(s, s, 1 << 64);
        scale = 1 << 128;
    }

    /// @dev TOKEN bought with `quoteAmount` at `price` (rounded down: the buyer gets no more than they paid for).
    function _tokensFor(uint256 quoteAmount, uint160 price, bool tokenIs0) internal pure returns (uint256) {
        (uint256 r, uint256 sc) = _ratio(price, tokenIs0); // TOKEN0: ratio is the divisor, so round it up
        return tokenIs0 ? FullMath.mulDiv(quoteAmount, sc, r) : FullMath.mulDiv(quoteAmount, r, sc);
    }

    /// @dev Quote needed for `tokenAmount` at `price` (rounded up: the insider is never short-changed).
    function _quoteFor(uint256 tokenAmount, uint160 price, bool tokenIs0) internal pure returns (uint256) {
        (uint256 r, uint256 sc) = _ratio(price, tokenIs0); // TOKEN1: ratio is the divisor, so round it down
        return tokenIs0 ? FullMath.mulDivRoundingUp(tokenAmount, r, sc) : FullMath.mulDivRoundingUp(tokenAmount, sc, r);
    }
}
