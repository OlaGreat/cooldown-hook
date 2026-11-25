// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CooldownHook} from "./CooldownHook.sol";

/// @title PlanRegistry
/// @notice Public sell plans for insider tokens (inspired by Rule 10b5-1 trading plans and Rule 144 volume limits).
///         An insider deposits tokens under a plan. The plan becomes active only after a cooling-off period. Every
///         way out has the same delay: an exit needs a public notice and then the cooling-off, and amended terms take
///         effect only after the cooling-off. The one immediate change is raising the minimum price, which only makes
///         the plan stricter.
/// @dev Selling works in epochs (the hook's EPOCH_LENGTH). Once per epoch anyone can call `rollover`, which:
///        1. credits each plan with its share of the last epoch's proceeds and takes the unsold tokens back,
///        2. gives each active plan a tranche of at most its pace for one epoch,
///        3. scales all tranches down to the pool's volume cap: `volumeCapBps` of the average organic buy volume
///           (AMM buys, excluding fills) over the last VOLUME_EPOCHS epochs,
///        4. puts the tranches into the hook, which sells them into buys.
///      So the hook only ever holds this epoch's tranches. A plan can't sell faster than its pace, and fills split
///      between plans in proportion to their tranches, with no loop on the swap path. If nobody calls `rollover`,
///      selling just slows down: only what is left of the last tranches is on sale.
///      A plan whose minimum price is above the pool price at rollover sits that epoch out (no tranche), and the
///      pool's floor is the highest minimum price among plans with a tranche on sale. So a plan can't freeze the
///      others' sales by asking for a price far above the market.
///      Only insiders the admin has approved for a pool can create plans there (insiders are known parties: team,
///      investors, treasury). This stops strangers from filling the plan slots or setting the floor. The admin can't
///      move anyone's tokens or proceeds, and revoking an insider doesn't affect plans they already have.
contract PlanRegistry is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    enum Status {
        None,
        Pending,
        Active,
        Exited
    }

    /// @param maxPerDay Most TOKEN the plan may sell per day (> 0).
    /// @param minSqrtPriceX96 Lowest price the insider accepts, as a pool sqrtPriceX96 (as CooldownHook). 0 = none.
    /// @param payout Where sale proceeds go.
    struct Terms {
        uint128 maxPerDay;
        uint160 minSqrtPriceX96;
        address payout;
    }

    struct Plan {
        address owner;
        PoolId poolId;
        Status status;
        uint64 activatesAt; // Pending: earliest activation time
        uint64 exitAt; // 0 = no exit notice; otherwise the earliest exit time
        uint64 nextTermsAt; // 0 = no amendment waiting; otherwise when `nextTerms` take effect
        uint128 amount; // TOKEN deposited
        uint128 declaredAllocation; // insider's total allocation, for the "% enrolled" signal
        uint128 reserve; // TOKEN held here, not yet offered for sale
        uint128 owed; // proceeds credited and not yet paid
        Terms terms;
        Terms nextTerms;
        uint256 shares; // this plan's part of the current tranches (= its tranche size when cut)
        uint256 accDebt; // pool accumulator value when this plan's tranche was cut (or last credited)
    }

    struct Pool {
        PoolKey key;
        CooldownHook.PoolConfig cfg; // fill parameters; the floor is overwritten from the active plans
        bool registered;
        uint16 volumeCapBps; // 0 = no volume cap (pace limits only)
        uint64 nextRollEpoch; // earliest epoch the next rollover may run in
        uint64 volFromEpoch; // first epoch whose organic volume isn't recorded yet
        uint8 volCount; // epochs recorded in the ring (up to VOLUME_EPOCHS)
        uint8 volIdx; // next ring slot to write
        uint128 lastHookProceeds; // hook proceeds already folded into `acc`
        uint256 volSum; // sum of the ring
        uint256 totalShares;
        uint256 acc; // proceeds per share, scaled by ACC
        uint256[] active; // ids of active plans (bounded by MAX_ACTIVE)
    }

    CooldownHook public immutable hook;
    uint64 public immutable coolingOff;
    uint64 public immutable epochLength;

    uint256 private constant ACC = 1 << 128;
    uint256 private constant BPS = 10_000;
    uint256 public constant MAX_ACTIVE = 32;
    /// @notice Epochs in the organic-volume average (28 one-day epochs = 4 weeks).
    uint256 public constant VOLUME_EPOCHS = 28;

    mapping(PoolId => Pool) internal pools;
    mapping(PoolId => uint256[VOLUME_EPOCHS]) internal volRing;
    mapping(uint256 => Plan) internal plans;
    mapping(PoolId => mapping(address => bool)) public isInsider;
    uint256 public nextPlanId = 1;

    event PoolRegistered(PoolId indexed poolId, CooldownHook.PoolConfig cfg, uint16 volumeCapBps);
    event PoolParamsSet(PoolId indexed poolId, CooldownHook.PoolConfig cfg, uint16 volumeCapBps);
    event PlanCreated(
        uint256 indexed planId,
        PoolId indexed poolId,
        address indexed owner,
        uint128 amount,
        uint128 declaredAllocation,
        Terms terms,
        uint64 activatesAt
    );
    event PlanActivated(uint256 indexed planId);
    event PlanToppedUp(uint256 indexed planId, uint128 amount);
    event InsiderSet(PoolId indexed poolId, address indexed insider, bool approved);
    event PlanAmended(uint256 indexed planId, Terms terms, uint64 effectiveAt);
    event MinPriceRaised(uint256 indexed planId, uint160 minSqrtPriceX96);
    event ExitNoticed(uint256 indexed planId, uint64 exitAt);
    event PlanExited(uint256 indexed planId, uint256 tokensReturned);
    event ProceedsClaimed(uint256 indexed planId, address indexed payout, uint256 amount);
    event FloorUpdated(PoolId indexed poolId, uint160 floorSqrtPriceX96);
    event Rollover(PoolId indexed poolId, uint64 indexed epoch, uint256 wanted, uint256 volumeCap, uint256 offered);
    event TrancheCut(uint256 indexed planId, uint64 indexed epoch, uint256 tokens);

    error PoolNotRegistered();
    error PoolAlreadyRegistered();
    error NotPlanOwner();
    error WrongStatus();
    error TooEarly();
    error ExitNoticeGiven();
    error NoExitNotice();
    error ZeroAmount();
    error ZeroPayout();
    error ZeroPace();
    error FeeOnTransferToken();
    error TooManyActivePlans();
    error NotARaise();
    error BadParams();
    error NotApprovedInsider();

    constructor(CooldownHook _hook, uint64 _coolingOff, address _owner) Ownable(_owner) {
        hook = _hook;
        coolingOff = _coolingOff;
        epochLength = _hook.EPOCH_LENGTH();
    }

    modifier onlyPlanOwner(uint256 id) {
        if (plans[id].owner != msg.sender) revert NotPlanOwner();
        _;
    }

    // ------------------------------------------------------------------ admin

    /// @notice Open a Cooldown pool for plans. The hook must already be owned by this registry.
    /// @param volumeCapBps Most the pool's plans may sell per epoch, as a share of average organic buy volume
    ///        (10_000 = 100%). 0 = no volume cap.
    function registerPool(PoolKey calldata key, CooldownHook.PoolConfig calldata cfg, uint16 volumeCapBps)
        external
        onlyOwner
    {
        PoolId id = key.toId();
        Pool storage p = pools[id];
        if (p.registered) revert PoolAlreadyRegistered();
        p.key = key;
        p.registered = true;
        uint64 e = _epoch();
        p.nextRollEpoch = e;
        p.volFromEpoch = e;
        _setParams(p, cfg, volumeCapBps);
        IERC20(Currency.unwrap(_token(p))).forceApprove(address(hook), type(uint256).max);
        emit PoolRegistered(id, cfg, volumeCapBps);
    }

    /// @notice Change fill parameters and the volume cap. The TOKEN side can't change and the floor always comes
    ///         from the active plans.
    function setPoolParams(PoolKey calldata key, CooldownHook.PoolConfig calldata cfg, uint16 volumeCapBps)
        external
        onlyOwner
    {
        Pool storage p = _pool(key.toId());
        _setParams(p, cfg, volumeCapBps);
        emit PoolParamsSet(key.toId(), cfg, volumeCapBps);
    }

    /// @notice Approve or revoke an address that may create plans in this pool. Existing plans are unaffected.
    function setInsider(PoolKey calldata key, address insider, bool approved) external onlyOwner {
        PoolId id = key.toId();
        _pool(id);
        isInsider[id][insider] = approved;
        emit InsiderSet(id, insider, approved);
    }

    function _setParams(Pool storage p, CooldownHook.PoolConfig calldata cfg, uint16 volumeCapBps) private {
        if (volumeCapBps > BPS) revert BadParams();
        CooldownHook.PoolConfig memory c = cfg;
        if (p.cfg.twapWindow != 0) c.tokenIsCurrency0 = p.cfg.tokenIsCurrency0; // side fixed after registration
        c.floorSqrtPriceX96 = p.cfg.floorSqrtPriceX96;
        p.cfg = c;
        p.volumeCapBps = volumeCapBps;
        hook.setPoolConfig(p.key, c);
    }

    // ------------------------------------------------------------------ insider actions

    /// @notice Deposit `amount` TOKEN under a new public plan. It can be activated after the cooling-off period.
    function createPlan(PoolKey calldata key, uint128 amount, uint128 declaredAllocation, Terms calldata terms)
        external
        nonReentrant
        returns (uint256 id)
    {
        PoolId poolId = key.toId();
        Pool storage p = _pool(poolId);
        if (!isInsider[poolId][msg.sender]) revert NotApprovedInsider();
        if (amount == 0) revert ZeroAmount();
        _checkTerms(terms);

        IERC20 token = IERC20(Currency.unwrap(_token(p)));
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) - before != amount) revert FeeOnTransferToken();

        id = nextPlanId++;
        Plan storage pl = plans[id];
        pl.owner = msg.sender;
        pl.poolId = poolId;
        pl.status = Status.Pending;
        pl.activatesAt = uint64(block.timestamp) + coolingOff;
        pl.amount = amount;
        pl.reserve = amount;
        pl.declaredAllocation = declaredAllocation;
        pl.terms = terms;
        emit PlanCreated(id, poolId, msg.sender, amount, declaredAllocation, terms, pl.activatesAt);
    }

    /// @notice Add TOKEN to an existing plan under its current terms (e.g. newly vested tokens from a stream). The
    ///         tokens join the plan's reserve and are sold no faster than its pace. Not allowed once an exit is noticed.
    function topUp(uint256 id, uint128 amount) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Pending && pl.status != Status.Active) revert WrongStatus();
        if (pl.exitAt != 0) revert ExitNoticeGiven();
        if (amount == 0) revert ZeroAmount();
        IERC20 token = IERC20(Currency.unwrap(_token(pools[pl.poolId])));
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) - before != amount) revert FeeOnTransferToken();
        pl.amount += amount;
        pl.reserve += amount;
        emit PlanToppedUp(id, amount);
    }

    /// @notice Make a plan active once its cooling-off has passed. Anyone can call this. Its first tranche is cut
    ///         at the next rollover.
    function activate(uint256 id) external nonReentrant {
        Plan storage pl = plans[id];
        if (pl.status != Status.Pending) revert WrongStatus();
        if (block.timestamp < pl.activatesAt) revert TooEarly();
        if (pl.exitAt != 0) revert ExitNoticeGiven();
        Pool storage p = pools[pl.poolId];
        if (p.active.length >= MAX_ACTIVE) revert TooManyActivePlans();
        pl.status = Status.Active;
        p.active.push(id);
        emit PlanActivated(id);
        _refreshFloor(p);
    }

    /// @notice Close the last epoch and offer the next tranches for sale. Anyone can call this, once per epoch.
    function rollover(PoolKey calldata key) external nonReentrant {
        PoolId poolId = key.toId();
        Pool storage p = _pool(poolId);
        uint64 e = _epoch();
        if (e < p.nextRollEpoch) revert TooEarly();
        p.nextRollEpoch = e + 1;

        // 1. Close the current tranches: credit proceeds, take the unsold tokens back into each plan's reserve.
        _sync(p);
        uint256 inv = _inventory(poolId);
        uint256 back;
        uint256 n = p.active.length;
        for (uint256 i; i < n; i++) {
            Plan storage pl = plans[p.active[i]];
            _credit(pl, p);
            if (p.totalShares != 0 && pl.shares != 0) {
                uint256 left = FullMath.mulDiv(pl.shares, inv, p.totalShares);
                pl.reserve += uint128(left);
                back += left;
            }
            pl.shares = 0;
        }
        p.totalShares = 0;
        if (back != 0) hook.withdrawInventory(p.key, address(this), uint128(back));

        // 2. Volume cap from the average organic buy volume of the recorded epochs.
        _recordVolume(p, poolId, e);
        uint256 cap = p.volCount == 0 ? 0 : p.volSum / p.volCount * p.volumeCapBps / BPS;

        // 3. New tranches: each plan's pace for one epoch, scaled down together to fit the cap. Plans asking more
        //    than the pool price sit this epoch out.
        uint256[] memory want = new uint256[](n);
        uint256 wanted;
        (uint160 spot,,,) = hook.poolManager().getSlot0(poolId);
        for (uint256 i; i < n; i++) {
            Plan storage pl = plans[p.active[i]];
            _applyDueTerms(pl);
            if (!_atLeast(spot, pl.terms.minSqrtPriceX96, p.cfg.tokenIsCurrency0)) continue;
            uint256 w = FullMath.mulDiv(pl.terms.maxPerDay, epochLength, 1 days);
            if (w > pl.reserve) w = pl.reserve;
            want[i] = w;
            wanted += w;
        }
        uint256 offer = (p.volumeCapBps != 0 && wanted > cap) ? cap : wanted;
        uint256 total;
        for (uint256 i; i < n && wanted != 0; i++) {
            uint256 t = FullMath.mulDiv(want[i], offer, wanted);
            if (t == 0) continue;
            Plan storage pl = plans[p.active[i]];
            pl.reserve -= uint128(t);
            pl.shares = t;
            pl.accDebt = p.acc;
            total += t;
            emit TrancheCut(p.active[i], e, t);
        }
        p.totalShares = total;
        if (total != 0) hook.deposit(p.key, uint128(total));
        emit Rollover(poolId, e, wanted, cap, total);
        _refreshFloor(p);
    }

    /// @notice Change a plan's terms. Pending plans restart their cooling-off. For active plans the current terms
    ///         keep applying and the new ones take effect after the cooling-off. Raising only the minimum price
    ///         takes effect at once (use `raiseMinPrice`).
    function amend(uint256 id, Terms calldata terms) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        _checkTerms(terms);
        if (pl.exitAt != 0) revert ExitNoticeGiven();
        uint64 effectiveAt = uint64(block.timestamp) + coolingOff;
        if (pl.status == Status.Pending) {
            pl.terms = terms;
            pl.activatesAt = effectiveAt;
        } else if (pl.status == Status.Active) {
            _applyDueTerms(pl);
            pl.nextTerms = terms;
            pl.nextTermsAt = effectiveAt;
        } else {
            revert WrongStatus();
        }
        emit PlanAmended(id, terms, effectiveAt);
    }

    /// @notice Raise the plan's minimum price now. This only makes the plan stricter, so it needs no cooling-off.
    function raiseMinPrice(uint256 id, uint160 minSqrtPriceX96) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Pending && pl.status != Status.Active) revert WrongStatus();
        Pool storage p = pools[pl.poolId];
        _applyDueTerms(pl);
        if (!_atLeast(minSqrtPriceX96, pl.terms.minSqrtPriceX96, p.cfg.tokenIsCurrency0)) revert NotARaise();
        pl.terms.minSqrtPriceX96 = minSqrtPriceX96;
        // A waiting amendment can't undercut the raise when it lands.
        if (pl.nextTermsAt != 0 && !_atLeast(pl.nextTerms.minSqrtPriceX96, minSqrtPriceX96, p.cfg.tokenIsCurrency0)) {
            pl.nextTerms.minSqrtPriceX96 = minSqrtPriceX96;
        }
        emit MinPriceRaised(id, minSqrtPriceX96);
        if (pl.status == Status.Active) _refreshFloor(p);
    }

    /// @notice Announce an exit. The plan keeps selling until `exitAt`, then the rest can be withdrawn.
    function noticeExit(uint256 id) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Pending && pl.status != Status.Active) revert WrongStatus();
        if (pl.exitAt != 0) revert ExitNoticeGiven();
        pl.exitAt = uint64(block.timestamp) + coolingOff;
        emit ExitNoticed(id, pl.exitAt);
    }

    /// @notice After the exit notice has run, return the unsold tokens to the owner and pay out all proceeds.
    function exit(uint256 id) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        if (pl.exitAt == 0) revert NoExitNotice();
        if (block.timestamp < pl.exitAt) revert TooEarly();
        Pool storage p = pools[pl.poolId];
        Status st = pl.status;
        if (st != Status.Pending && st != Status.Active) revert WrongStatus();

        uint256 fromHook;
        if (st == Status.Active) {
            _applyDueTerms(pl);
            _sync(p);
            _credit(pl, p);
            _pay(id, pl, p);
            if (p.totalShares != 0 && pl.shares != 0) {
                fromHook = FullMath.mulDiv(pl.shares, _inventory(pl.poolId), p.totalShares);
                p.totalShares -= pl.shares;
            }
            pl.shares = 0;
            _removeActive(p, id);
        }
        uint256 fromReserve = pl.reserve;
        pl.reserve = 0;
        pl.status = Status.Exited;
        if (fromHook != 0) hook.withdrawInventory(p.key, pl.owner, uint128(fromHook));
        if (fromReserve != 0) IERC20(Currency.unwrap(_token(p))).safeTransfer(pl.owner, fromReserve);
        if (st == Status.Active) _refreshFloor(p);
        emit PlanExited(id, fromHook + fromReserve);
    }

    /// @notice Pay a plan's sale proceeds to its payout address. Anyone can call this.
    function claim(uint256 id) external nonReentrant returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Active) revert WrongStatus();
        Pool storage p = pools[pl.poolId];
        _applyDueTerms(pl);
        _sync(p);
        _credit(pl, p);
        return _pay(id, pl, p);
    }

    /// @notice Apply an amendment whose cooling-off has passed, and update the pool floor. Anyone can call this.
    function applyTerms(uint256 id) external nonReentrant {
        Plan storage pl = plans[id];
        if (pl.status != Status.Active) revert WrongStatus();
        if (pl.nextTermsAt == 0 || block.timestamp < pl.nextTermsAt) revert TooEarly();
        _applyDueTerms(pl);
        _refreshFloor(pools[pl.poolId]);
    }

    // ------------------------------------------------------------------ views

    function getPlan(uint256 id) external view returns (Plan memory) {
        return plans[id];
    }

    /// @notice The terms in force now (an amendment counts once its cooling-off has passed).
    function currentTerms(uint256 id) public view returns (Terms memory) {
        Plan storage pl = plans[id];
        return (pl.nextTermsAt != 0 && block.timestamp >= pl.nextTermsAt) ? pl.nextTerms : pl.terms;
    }

    /// @notice Unsold TOKEN of a plan: its reserve plus what is left of its current tranche.
    function remaining(uint256 id) external view returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status == Status.Exited || pl.status == Status.None) return 0;
        return pl.reserve + _trancheLeft(pl, pools[pl.poolId]);
    }

    /// @notice What is left of a plan's current tranche (on sale in the hook now).
    function onSale(uint256 id) external view returns (uint256) {
        Plan storage pl = plans[id];
        return pl.status == Status.Active ? _trancheLeft(pl, pools[pl.poolId]) : 0;
    }

    /// @notice Proceeds a plan could claim now.
    function claimable(uint256 id) external view returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Active) return 0;
        Pool storage p = pools[pl.poolId];
        uint256 acc = p.acc;
        if (p.totalShares != 0) {
            (, uint128 proceeds,,) = hook.books(pl.poolId);
            acc += FullMath.mulDiv(proceeds - p.lastHookProceeds, ACC, p.totalShares);
        }
        return pl.owed + FullMath.mulDiv(pl.shares, acc - pl.accDebt, ACC);
    }

    /// @notice Average organic buy volume per epoch over the recorded epochs, and how many epochs that covers.
    function volumeAverage(PoolId poolId) external view returns (uint256 avg, uint256 epochs) {
        Pool storage p = pools[poolId];
        epochs = p.volCount;
        avg = epochs == 0 ? 0 : p.volSum / epochs;
    }

    function activePlans(PoolId poolId) external view returns (uint256[] memory) {
        return pools[poolId].active;
    }

    function poolFloor(PoolId poolId) external view returns (uint160) {
        return pools[poolId].cfg.floorSqrtPriceX96;
    }

    // ------------------------------------------------------------------ internals

    function _epoch() private view returns (uint64) {
        return hook.epochOf(block.timestamp);
    }

    function _checkTerms(Terms calldata terms) private pure {
        if (terms.payout == address(0)) revert ZeroPayout();
        if (terms.maxPerDay == 0) revert ZeroPace();
    }

    function _pool(PoolId id) private view returns (Pool storage p) {
        p = pools[id];
        if (!p.registered) revert PoolNotRegistered();
    }

    function _token(Pool storage p) private view returns (Currency) {
        return p.cfg.tokenIsCurrency0 ? p.key.currency0 : p.key.currency1;
    }

    function _inventory(PoolId id) private view returns (uint256 inv) {
        (inv,,,) = hook.books(id);
    }

    function _trancheLeft(Plan storage pl, Pool storage p) private view returns (uint256) {
        if (p.totalShares == 0 || pl.shares == 0) return 0;
        return FullMath.mulDiv(pl.shares, _inventory(pl.poolId), p.totalShares);
    }

    /// @dev Fold proceeds earned by fills since the last sync into the per-share accumulator. Shares only change in
    ///      registry calls, which sync first, so splitting the whole difference by today's shares is exact.
    function _sync(Pool storage p) private {
        (, uint128 proceeds,,) = hook.books(p.key.toId());
        uint256 delta = proceeds - p.lastHookProceeds;
        if (delta != 0 && p.totalShares != 0) p.acc += FullMath.mulDiv(delta, ACC, p.totalShares);
        p.lastHookProceeds = proceeds;
    }

    /// @dev Move a plan's accrued proceeds into `owed` (call `_sync` first).
    function _credit(Plan storage pl, Pool storage p) private {
        if (pl.shares != 0) pl.owed += uint128(FullMath.mulDiv(pl.shares, p.acc - pl.accDebt, ACC));
        pl.accDebt = p.acc;
    }

    function _pay(uint256 id, Plan storage pl, Pool storage p) private returns (uint256 amount) {
        amount = pl.owed;
        if (amount == 0) return 0;
        pl.owed = 0;
        p.lastHookProceeds -= uint128(amount);
        hook.withdrawProceeds(p.key, pl.terms.payout, uint128(amount));
        emit ProceedsClaimed(id, pl.terms.payout, amount);
    }

    /// @dev Push the organic buy volume of every finished epoch since the last record into the ring (at most the
    ///      last VOLUME_EPOCHS of them; older ones would be overwritten anyway).
    function _recordVolume(Pool storage p, PoolId id, uint64 e) private {
        uint64 from = p.volFromEpoch;
        if (e > from + VOLUME_EPOCHS) from = e - uint64(VOLUME_EPOCHS);
        uint256[VOLUME_EPOCHS] storage ring = volRing[id];
        for (uint64 ep = from; ep < e; ep++) {
            uint256 v = hook.organicBuyVolume(id, ep);
            if (p.volCount == VOLUME_EPOCHS) p.volSum -= ring[p.volIdx];
            else p.volCount++;
            ring[p.volIdx] = v;
            p.volSum += v;
            p.volIdx = uint8((p.volIdx + 1) % VOLUME_EPOCHS);
        }
        if (e > p.volFromEpoch) p.volFromEpoch = e;
    }

    function _applyDueTerms(Plan storage pl) private {
        if (pl.nextTermsAt != 0 && block.timestamp >= pl.nextTermsAt) {
            pl.terms = pl.nextTerms;
            pl.nextTermsAt = 0;
            delete pl.nextTerms;
        }
    }

    /// @dev Pool floor = the highest minimum price among plans with a tranche on sale (amendments count once their
    ///      cooling-off has passed).
    function _refreshFloor(Pool storage p) private {
        bool t0 = p.cfg.tokenIsCurrency0;
        uint160 floor;
        for (uint256 i; i < p.active.length; i++) {
            if (plans[p.active[i]].shares == 0) continue;
            uint160 m = currentTerms(p.active[i]).minSqrtPriceX96;
            if (_atLeast(m, floor, t0)) floor = m;
        }
        if (floor != p.cfg.floorSqrtPriceX96) {
            p.cfg.floorSqrtPriceX96 = floor;
            hook.setPoolConfig(p.key, p.cfg);
            emit FloorUpdated(p.key.toId(), floor);
        }
    }

    function _removeActive(Pool storage p, uint256 id) private {
        for (uint256 i; i < p.active.length; i++) {
            if (p.active[i] == id) {
                p.active[i] = p.active[p.active.length - 1];
                p.active.pop();
                return;
            }
        }
    }

    /// @dev True if price `a` is at least price `b` for the insider. 0 means "no minimum" (the lowest).
    ///      TOKEN = currency0: a higher sqrtPrice is a higher TOKEN price. TOKEN = currency1: a lower one is.
    function _atLeast(uint160 a, uint160 b, bool tokenIs0) private pure returns (bool) {
        if (b == 0) return true;
        if (a == 0) return false;
        return tokenIs0 ? a >= b : a <= b;
    }
}
