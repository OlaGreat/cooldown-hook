// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CooldownHook} from "./CooldownHook.sol";

/// @title PlanRegistry
/// @notice Public sell plans for insider tokens (inspired by Rule 10b5-1 trading plans). An insider deposits tokens
///         under a plan. The plan becomes active only after a cooling-off period, and only active plans' tokens are
///         sold, by CooldownHook, into incoming buys. Every way out has the same delay: an exit needs a public
///         notice and then the cooling-off, and amended terms take effect only after the cooling-off. The one
///         immediate change is raising the minimum price, which only makes the plan stricter.
/// @dev The registry owns the hook. Per pool, the hook holds one combined inventory of all active plans, so the swap
///      path never loops over plans. Each plan holds shares of that inventory: a fill shrinks every active plan by
///      the same fraction, and fill proceeds are split by share through an accumulator ("rewards per share").
///      A pool's floor is the highest minimum price among its active plans.
///      Pace (`maxPerDay`) and the declared allocation are published with the plan but not yet enforced on-chain.
contract PlanRegistry is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum Status {
        None,
        Pending,
        Active,
        Exited
    }

    /// @param maxPerDay Most TOKEN the insider intends to sell per day (published; not yet enforced on-chain).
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
        uint32 generation; // which share series of the pool this plan's shares belong to
        uint128 amount; // TOKEN deposited
        uint128 declaredAllocation; // insider's total allocation, for the "% enrolled" signal
        Terms terms;
        Terms nextTerms;
        uint256 shares;
        uint256 accDebt; // pool accumulator value already paid out (or not owed) to this plan
    }

    struct Pool {
        PoolKey key;
        CooldownHook.PoolConfig cfg; // fill parameters; the floor is overwritten from the active plans
        bool registered;
        uint32 generation;
        uint128 lastHookProceeds; // hook proceeds already folded into `acc`
        uint256 totalShares;
        uint256 acc; // proceeds per share, scaled by ACC
        uint256[] active; // ids of active plans (bounded by MAX_ACTIVE)
    }

    CooldownHook public immutable hook;
    uint64 public immutable coolingOff;

    uint256 private constant ACC = 1 << 128;
    /// @dev When the inventory has shrunk to less than 1/MAX_RATIO of the shares, the pool is treated as sold out
    ///      and new deposits start a new share series. This keeps share amounts bounded.
    uint256 private constant MAX_RATIO = 1e12;
    uint256 public constant MAX_ACTIVE = 32;

    mapping(PoolId => Pool) internal pools;
    mapping(PoolId => mapping(uint32 => uint256)) internal finalAcc; // accumulator at the end of each share series
    mapping(uint256 => Plan) internal plans;
    uint256 public nextPlanId = 1;

    event PoolRegistered(PoolId indexed poolId, CooldownHook.PoolConfig cfg);
    event PlanCreated(
        uint256 indexed planId,
        PoolId indexed poolId,
        address indexed owner,
        uint128 amount,
        uint128 declaredAllocation,
        Terms terms,
        uint64 activatesAt
    );
    event PlanActivated(uint256 indexed planId, uint256 shares);
    event PlanAmended(uint256 indexed planId, Terms terms, uint64 effectiveAt);
    event MinPriceRaised(uint256 indexed planId, uint160 minSqrtPriceX96);
    event ExitNoticed(uint256 indexed planId, uint64 exitAt);
    event PlanExited(uint256 indexed planId, uint256 tokensReturned);
    event ProceedsClaimed(uint256 indexed planId, address indexed payout, uint256 amount);
    event FloorUpdated(PoolId indexed poolId, uint160 floorSqrtPriceX96);

    error PoolNotRegistered();
    error PoolAlreadyRegistered();
    error NotPlanOwner();
    error WrongStatus();
    error TooEarly();
    error ExitNoticeGiven();
    error NoExitNotice();
    error ZeroAmount();
    error ZeroPayout();
    error FeeOnTransferToken();
    error TooManyActivePlans();
    error NotARaise();

    constructor(CooldownHook _hook, uint64 _coolingOff, address _owner) Ownable(_owner) {
        hook = _hook;
        coolingOff = _coolingOff;
    }

    modifier onlyPlanOwner(uint256 id) {
        if (plans[id].owner != msg.sender) revert NotPlanOwner();
        _;
    }

    // ------------------------------------------------------------------ admin

    /// @notice Open a Cooldown pool for plans. The hook must already be owned by this registry.
    function registerPool(PoolKey calldata key, CooldownHook.PoolConfig calldata cfg) external onlyOwner {
        PoolId id = key.toId();
        Pool storage p = pools[id];
        if (p.registered) revert PoolAlreadyRegistered();
        p.key = key;
        p.registered = true;
        _setCfg(p, cfg);
        IERC20(Currency.unwrap(_token(p))).forceApprove(address(hook), type(uint256).max);
        emit PoolRegistered(id, cfg);
    }

    /// @notice Change fill parameters (share of each buy, premium, TWAP window, block cap, on/off).
    ///         The TOKEN side can't change and the floor always comes from the active plans.
    function setPoolParams(PoolKey calldata key, CooldownHook.PoolConfig calldata cfg) external onlyOwner {
        Pool storage p = _pool(key.toId());
        _setCfg(p, cfg);
    }

    function _setCfg(Pool storage p, CooldownHook.PoolConfig calldata cfg) private {
        CooldownHook.PoolConfig memory c = cfg;
        if (p.cfg.twapWindow != 0) c.tokenIsCurrency0 = p.cfg.tokenIsCurrency0; // side fixed after registration
        c.floorSqrtPriceX96 = p.cfg.floorSqrtPriceX96;
        p.cfg = c;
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
        if (amount == 0) revert ZeroAmount();
        if (terms.payout == address(0)) revert ZeroPayout();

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
        pl.declaredAllocation = declaredAllocation;
        pl.terms = terms;
        emit PlanCreated(id, poolId, msg.sender, amount, declaredAllocation, terms, pl.activatesAt);
    }

    /// @notice Move a plan's tokens into the hook once its cooling-off has passed. Anyone can call this.
    function activate(uint256 id) external nonReentrant {
        Plan storage pl = plans[id];
        if (pl.status != Status.Pending) revert WrongStatus();
        if (block.timestamp < pl.activatesAt) revert TooEarly();
        if (pl.exitAt != 0) revert ExitNoticeGiven();
        Pool storage p = pools[pl.poolId];
        if (p.active.length >= MAX_ACTIVE) _prune(p);
        if (p.active.length >= MAX_ACTIVE) revert TooManyActivePlans();

        _sync(p);
        uint256 inv = _inventory(pl.poolId);
        if (p.totalShares != 0 && (inv == 0 || p.totalShares / inv >= MAX_RATIO)) {
            // Everything (but dust) has been sold: close this share series and start a new one.
            finalAcc[pl.poolId][p.generation] = p.acc;
            p.generation++;
            p.totalShares = 0;
        }
        uint256 shares = p.totalShares == 0 ? pl.amount : FullMath.mulDiv(pl.amount, p.totalShares, inv);
        p.totalShares += shares;
        pl.shares = shares;
        pl.generation = p.generation;
        pl.accDebt = p.acc;
        pl.status = Status.Active;
        p.active.push(id);

        hook.deposit(p.key, pl.amount);
        emit PlanActivated(id, shares);
        _refreshFloor(p);
    }

    /// @notice Change a plan's terms. Pending plans restart their cooling-off. For active plans the current terms
    ///         keep applying and the new ones take effect after the cooling-off. Raising only the minimum price
    ///         takes effect at once (use `raiseMinPrice`).
    function amend(uint256 id, Terms calldata terms) external nonReentrant onlyPlanOwner(id) {
        Plan storage pl = plans[id];
        if (terms.payout == address(0)) revert ZeroPayout();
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
        uint256 returned;
        if (pl.status == Status.Pending) {
            returned = pl.amount;
            pl.status = Status.Exited;
            IERC20(Currency.unwrap(_token(p))).safeTransfer(pl.owner, returned);
        } else if (pl.status == Status.Active) {
            _applyDueTerms(pl);
            _claim(id, pl, p);
            if (pl.generation == p.generation) {
                returned = _remaining(pl, p);
                p.totalShares -= pl.shares;
            }
            pl.shares = 0;
            pl.status = Status.Exited;
            _removeActive(p, id);
            if (returned != 0) hook.withdrawInventory(p.key, pl.owner, uint128(returned));
            _refreshFloor(p);
        } else {
            revert WrongStatus();
        }
        emit PlanExited(id, returned);
    }

    /// @notice Pay a plan's sale proceeds to its payout address. Anyone can call this.
    function claim(uint256 id) external nonReentrant returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Active) revert WrongStatus();
        _applyDueTerms(pl);
        return _claim(id, pl, pools[pl.poolId]);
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

    /// @notice Unsold TOKEN of a plan.
    function remaining(uint256 id) external view returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status == Status.Pending) return pl.amount;
        if (pl.status != Status.Active) return 0;
        Pool storage p = pools[pl.poolId];
        return pl.generation == p.generation ? _remaining(pl, p) : 0;
    }

    /// @notice Proceeds a plan could claim now.
    function claimable(uint256 id) external view returns (uint256) {
        Plan storage pl = plans[id];
        if (pl.status != Status.Active) return 0;
        Pool storage p = pools[pl.poolId];
        uint256 acc = p.acc;
        if (pl.generation == p.generation && p.totalShares != 0) {
            (, uint128 proceeds,,) = hook.books(pl.poolId);
            acc += FullMath.mulDiv(proceeds - p.lastHookProceeds, ACC, p.totalShares);
        }
        return FullMath.mulDiv(pl.shares, _accOf(pl, p, acc) - pl.accDebt, ACC);
    }

    function activePlans(PoolId poolId) external view returns (uint256[] memory) {
        return pools[poolId].active;
    }

    function poolFloor(PoolId poolId) external view returns (uint160) {
        return pools[poolId].cfg.floorSqrtPriceX96;
    }

    // ------------------------------------------------------------------ internals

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

    function _remaining(Plan storage pl, Pool storage p) private view returns (uint256) {
        if (p.totalShares == 0) return 0;
        return FullMath.mulDiv(pl.shares, _inventory(pl.poolId), p.totalShares);
    }

    function _accOf(Plan storage pl, Pool storage p, uint256 liveAcc) private view returns (uint256) {
        return pl.generation == p.generation ? liveAcc : finalAcc[pl.poolId][pl.generation];
    }

    /// @dev Fold proceeds earned by fills since the last sync into the per-share accumulator. Between two registry
    ///      actions the shares don't change, so splitting the whole difference by today's shares is exact.
    function _sync(Pool storage p) private {
        (, uint128 proceeds,,) = hook.books(p.key.toId());
        uint256 delta = proceeds - p.lastHookProceeds;
        if (delta != 0 && p.totalShares != 0) p.acc += FullMath.mulDiv(delta, ACC, p.totalShares);
        p.lastHookProceeds = proceeds;
    }

    function _claim(uint256 id, Plan storage pl, Pool storage p) private returns (uint256 amount) {
        _sync(p);
        uint256 acc = _accOf(pl, p, p.acc);
        amount = FullMath.mulDiv(pl.shares, acc - pl.accDebt, ACC);
        pl.accDebt = acc;
        if (amount == 0) return 0;
        p.lastHookProceeds -= uint128(amount);
        hook.withdrawProceeds(p.key, pl.terms.payout, uint128(amount));
        emit ProceedsClaimed(id, pl.terms.payout, amount);
    }

    function _applyDueTerms(Plan storage pl) private {
        if (pl.nextTermsAt != 0 && block.timestamp >= pl.nextTermsAt) {
            pl.terms = pl.nextTerms;
            pl.nextTermsAt = 0;
            delete pl.nextTerms;
        }
    }

    /// @dev Pool floor = the highest minimum price among active plans of the current share series (amendments
    ///      count only once their cooling-off has passed). Also drops sold-out plans of older series from the list.
    function _refreshFloor(Pool storage p) private {
        _prune(p);
        bool t0 = p.cfg.tokenIsCurrency0;
        uint160 floor;
        for (uint256 i; i < p.active.length; i++) {
            uint160 m = currentTerms(p.active[i]).minSqrtPriceX96;
            if (_atLeast(m, floor, t0)) floor = m;
        }
        if (floor != p.cfg.floorSqrtPriceX96) {
            p.cfg.floorSqrtPriceX96 = floor;
            hook.setPoolConfig(p.key, p.cfg);
            emit FloorUpdated(p.key.toId(), floor);
        }
    }

    function _prune(Pool storage p) private {
        for (uint256 i; i < p.active.length;) {
            if (plans[p.active[i]].generation != p.generation) {
                p.active[i] = p.active[p.active.length - 1];
                p.active.pop();
            } else {
                i++;
            }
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
