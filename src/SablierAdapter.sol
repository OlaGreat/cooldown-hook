// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ISablierLockupMinimal} from "./interfaces/ISablierLockupMinimal.sol";
import {CooldownHook} from "./CooldownHook.sol";
import {PlanRegistry} from "./PlanRegistry.sol";

/// @title SablierAdapter
/// @notice Puts a Sablier vesting stream under a Cooldown plan: as tokens vest, they go into the plan instead of to the
///         insider's wallet, so they can only be sold into buys, at the plan's pace, or leave through the plan's exit
///         notice.
///
///         Two ways in:
///         - Transfer: the insider owns the stream NFT and moves it here. The stream must be transferable.
///         - Direct: the team creates the stream with this contract as recipient, and the stream's sender names the
///           beneficiary (`assignBeneficiary`). Works for non-transferable streams too.
///         Either way the stream must be non-cancelable (L2): otherwise its sender could cancel it and take back the
///         unvested tokens. A team can make a stream non-cancelable with Sablier's `renounce`.
///
///         `pull` (anyone can call it, paying Sablier's withdrawal fee) withdraws what has vested into the plan. The
///         first pull with tokens creates the plan, so its cooling-off starts then. The beneficiary controls the
///         plan through this contract (amend, raise the minimum price, exit). Proceeds go to the plan's payout address.
///
///         Exit: notice, then the registry's cooling-off. At exit the unsold tokens go to the beneficiary, and so does
///         the stream: the NFT itself if it is transferable, otherwise every later pull forwards straight to them.
/// @dev The PlanRegistry admin must approve this contract as an insider of the pool (it creates the plans). The
///      adapter in turn only accepts beneficiaries the registry approved for that pool.
contract SablierAdapter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum State {
        None,
        Enrolled,
        Exiting,
        Exited
    }

    struct Enrollment {
        address beneficiary;
        State state;
        bool nftReturned;
        uint64 exitAt; // only used while no plan exists yet
        uint128 declaredAllocation;
        uint128 held; // tokens pulled during an exit notice, paid out at exit
        uint256 planId; // 0 until the first pull with tokens
        PoolKey key;
        PlanRegistry.Terms terms; // terms for the plan (used when it is created)
    }

    ISablierLockupMinimal public immutable lockup;
    PlanRegistry public immutable registry;
    CooldownHook public immutable hook;

    mapping(uint256 streamId => Enrollment) internal enrollments;
    mapping(uint256 streamId => address) public assignedBeneficiary;

    event BeneficiaryAssigned(uint256 indexed streamId, address indexed beneficiary);
    event Enrolled(uint256 indexed streamId, address indexed beneficiary, PoolId indexed poolId, bool direct);
    event Pulled(uint256 indexed streamId, uint256 amount, uint256 planId);
    event ExitNoticed(uint256 indexed streamId);
    event Exited(uint256 indexed streamId, uint256 tokensReturned, bool nftReturned);

    error NotStreamOwner();
    error NotSender();
    error AlreadyAssigned();
    error WrongState();
    error NotBeneficiary();
    error StreamIsCancelable();
    error StreamIsDepleted();
    error StreamNotTransferable();
    error WrongToken();
    error PoolNotConfigured();
    error NotApprovedInsider();
    error BadTerms();
    error FeeTooLow();
    error TooEarly();
    error RefundFailed();

    constructor(ISablierLockupMinimal _lockup, PlanRegistry _registry) {
        lockup = _lockup;
        registry = _registry;
        hook = _registry.hook();
    }

    modifier onlyBeneficiary(uint256 streamId) {
        if (enrollments[streamId].beneficiary != msg.sender) revert NotBeneficiary();
        _;
    }

    // ------------------------------------------------------------------ getting in

    /// @notice Direct mode: the stream's sender names who benefits from a stream created with this contract as
    ///         recipient. Once only.
    function assignBeneficiary(uint256 streamId, address beneficiary) external {
        if (lockup.ownerOf(streamId) != address(this)) revert NotStreamOwner();
        if (lockup.getSender(streamId) != msg.sender) revert NotSender();
        if (assignedBeneficiary[streamId] != address(0) || enrollments[streamId].state != State.None) {
            revert AlreadyAssigned();
        }
        if (beneficiary == address(0)) revert BadTerms();
        assignedBeneficiary[streamId] = beneficiary;
        emit BeneficiaryAssigned(streamId, beneficiary);
    }

    /// @notice Put a stream under a Cooldown plan in `key`'s pool. In transfer mode, approve this contract for the
    ///         NFT first. Send ETH to cover Sablier's withdrawal fee if anything has vested (excess is refunded).
    function enroll(
        uint256 streamId,
        PoolKey calldata key,
        uint128 declaredAllocation,
        PlanRegistry.Terms calldata terms
    ) external payable nonReentrant {
        Enrollment storage e = enrollments[streamId];
        if (e.state != State.None) revert WrongState();
        if (lockup.isCancelable(streamId)) revert StreamIsCancelable();
        if (lockup.isDepleted(streamId)) revert StreamIsDepleted();
        if (terms.payout == address(0) || terms.maxPerDay == 0) revert BadTerms();

        PoolId poolId = key.toId();
        (, bool tokenIs0,,, uint32 twapWindow,,) = hook.configs(poolId);
        if (twapWindow == 0) revert PoolNotConfigured();
        Currency token = tokenIs0 ? key.currency0 : key.currency1;
        if (address(lockup.getUnderlyingToken(streamId)) != Currency.unwrap(token)) revert WrongToken();
        if (!registry.isInsider(poolId, msg.sender)) revert NotApprovedInsider();

        bool direct;
        address owner = lockup.ownerOf(streamId);
        if (owner == msg.sender) {
            if (!lockup.isTransferable(streamId)) revert StreamNotTransferable();
            lockup.transferFrom(msg.sender, address(this), streamId);
        } else if (owner == address(this) && assignedBeneficiary[streamId] == msg.sender) {
            direct = true;
        } else {
            revert NotStreamOwner();
        }

        e.beneficiary = msg.sender;
        e.state = State.Enrolled;
        e.key = key;
        e.declaredAllocation = declaredAllocation;
        e.terms = terms;
        emit Enrolled(streamId, msg.sender, poolId, direct);

        _pull(streamId, e);
    }

    // ------------------------------------------------------------------ vested tokens into the plan

    /// @notice Withdraw what has vested and route it: into the plan, held during an exit notice, or to the
    ///         beneficiary after exit. Anyone can call this; send ETH for Sablier's fee (excess is refunded).
    function pull(uint256 streamId) external payable nonReentrant returns (uint256) {
        Enrollment storage e = enrollments[streamId];
        if (e.state == State.None || e.nftReturned) revert WrongState();
        return _pull(streamId, e);
    }

    function _pull(uint256 streamId, Enrollment storage e) private returns (uint256 got) {
        uint128 amount = lockup.withdrawableAmountOf(streamId);
        uint256 fee;
        if (amount != 0) {
            fee = lockup.calculateMinFeeWei(streamId);
            if (msg.value < fee) revert FeeTooLow();
            IERC20 token = lockup.getUnderlyingToken(streamId);
            uint256 before = token.balanceOf(address(this));
            lockup.withdraw{value: fee}(streamId, address(this), amount);
            got = token.balanceOf(address(this)) - before;
            _route(streamId, e, token, got);
        }
        if (msg.value > fee) {
            (bool ok,) = msg.sender.call{value: msg.value - fee}("");
            if (!ok) revert RefundFailed();
        }
        emit Pulled(streamId, got, e.planId);
    }

    function _route(uint256, Enrollment storage e, IERC20 token, uint256 got) private {
        if (got == 0) return;
        if (e.state == State.Enrolled) {
            token.forceApprove(address(registry), got);
            if (e.planId == 0) {
                e.planId = registry.createPlan(e.key, uint128(got), e.declaredAllocation, e.terms);
            } else {
                registry.topUp(e.planId, uint128(got));
            }
        } else if (e.state == State.Exiting) {
            e.held += uint128(got);
        } else {
            token.safeTransfer(e.beneficiary, got); // Exited: the stream now pays the beneficiary
        }
    }

    // ------------------------------------------------------------------ the beneficiary's controls

    /// @notice Change the plan's terms (they wait out the registry's cooling-off). Before the plan exists, this sets
    ///         the terms it will be created with.
    function amend(uint256 streamId, PlanRegistry.Terms calldata terms)
        external
        nonReentrant
        onlyBeneficiary(streamId)
    {
        Enrollment storage e = enrollments[streamId];
        if (e.state != State.Enrolled) revert WrongState();
        if (terms.payout == address(0) || terms.maxPerDay == 0) revert BadTerms();
        if (e.planId != 0) registry.amend(e.planId, terms);
        else e.terms = terms;
    }

    /// @notice Raise the plan's minimum price now.
    function raiseMinPrice(uint256 streamId, uint160 minSqrtPriceX96) external nonReentrant onlyBeneficiary(streamId) {
        Enrollment storage e = enrollments[streamId];
        if (e.state != State.Enrolled && e.state != State.Exiting) revert WrongState();
        if (e.planId != 0) registry.raiseMinPrice(e.planId, minSqrtPriceX96);
        else e.terms.minSqrtPriceX96 = minSqrtPriceX96;
    }

    /// @notice Announce an exit. With a plan, this is the plan's public exit notice; without one yet, the same
    ///         cooling-off applies here.
    function noticeExit(uint256 streamId) external nonReentrant onlyBeneficiary(streamId) {
        Enrollment storage e = enrollments[streamId];
        if (e.state != State.Enrolled) revert WrongState();
        e.state = State.Exiting;
        if (e.planId != 0) registry.noticeExit(e.planId);
        else e.exitAt = uint64(block.timestamp) + registry.coolingOff();
        emit ExitNoticed(streamId);
    }

    /// @notice After the notice has run: unsold and held tokens go to the beneficiary, and so does the stream.
    function exit(uint256 streamId) external nonReentrant onlyBeneficiary(streamId) {
        Enrollment storage e = enrollments[streamId];
        if (e.state != State.Exiting) revert WrongState();
        IERC20 token = lockup.getUnderlyingToken(streamId);
        uint256 returned;
        if (e.planId != 0) {
            uint256 before = token.balanceOf(address(this));
            registry.exit(e.planId); // reverts until the registry's notice has run
            returned = token.balanceOf(address(this)) - before;
        } else if (block.timestamp < e.exitAt) {
            revert TooEarly();
        }
        returned += e.held;
        e.held = 0;
        e.state = State.Exited;
        if (returned != 0) token.safeTransfer(e.beneficiary, returned);

        // Hand the stream back if Sablier allows it; otherwise keep forwarding what vests (see `_route`).
        if (lockup.isTransferable(streamId)) {
            e.nftReturned = true;
            lockup.transferFrom(address(this), e.beneficiary, streamId);
        }
        emit Exited(streamId, returned, e.nftReturned);
    }

    // ------------------------------------------------------------------ views

    function getEnrollment(uint256 streamId) external view returns (Enrollment memory) {
        return enrollments[streamId];
    }
}
