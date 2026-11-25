// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Test double for Sablier Lockup v4.0 with linear vesting. It copies the behaviour Cooldown relies on, as read in
///      sablier-labs/evm-monorepo (tag "lockup at v4.0", SablierLockup.sol):
///      - withdraw: reverts if depleted, `to` is zero, amount is zero or over the withdrawable amount, `to` isn't the
///        recipient while the caller is neither the recipient nor approved, or `msg.value` is below the minimum fee;
///        the fee is kept (no refund); marks the stream depleted once everything is withdrawn.
///      - NFT transfers revert for non-transferable streams (`_update`); minting uses `_mint` (no receiver check).
///      - renounce: sender only, cancelable streams only; makes the stream non-cancelable forever.
///      - cancel: sender only; refunds the unvested part to the sender.
contract MockLockup is ERC721 {
    struct Stream {
        address sender;
        IERC20 token;
        uint128 deposited;
        uint128 withdrawn;
        uint128 refunded;
        uint40 start;
        uint40 end;
        bool cancelable;
        bool transferable;
        bool depleted;
        bool canceled;
    }

    mapping(uint256 => Stream) public streams;
    uint256 public nextStreamId = 1;
    uint256 public minFeeWei;
    uint256 public feesCollected;

    error NotTransferable(uint256 id);
    error Depleted(uint256 id);
    error WithdrawToZero();
    error WithdrawalAddressNotRecipient();
    error AmountZero();
    error Overdraw();
    error InsufficientFee(uint256 paid, uint256 min);
    error Unauthorized();
    error NotCancelable();

    constructor() ERC721("Mock Sablier Lockup", "MSL") {}

    function setMinFee(uint256 fee) external {
        minFeeWei = fee;
    }

    function create(
        address recipient,
        IERC20 token,
        uint128 amount,
        uint40 start,
        uint40 duration,
        bool cancelable,
        bool transferable
    ) external returns (uint256 id) {
        id = nextStreamId++;
        token.transferFrom(msg.sender, address(this), amount);
        streams[id] = Stream({
            sender: msg.sender,
            token: token,
            deposited: amount,
            withdrawn: 0,
            refunded: 0,
            start: start,
            end: start + duration,
            cancelable: cancelable,
            transferable: transferable,
            depleted: false,
            canceled: false
        });
        _mint(recipient, id);
    }

    function _streamed(uint256 id) internal view returns (uint128) {
        Stream storage s = streams[id];
        if (s.canceled) return s.deposited - s.refunded;
        if (block.timestamp <= s.start) return 0;
        if (block.timestamp >= s.end) return s.deposited;
        return uint128(uint256(s.deposited) * (block.timestamp - s.start) / (s.end - s.start));
    }

    function withdrawableAmountOf(uint256 id) public view returns (uint128) {
        return _streamed(id) - streams[id].withdrawn;
    }

    function withdraw(uint256 id, address to, uint128 amount) public payable {
        Stream storage s = streams[id];
        if (s.depleted) revert Depleted(id);
        if (to == address(0)) revert WithdrawToZero();
        address recipient = _ownerOf(id);
        if (to != recipient && !_isAuthorized(recipient, msg.sender, id)) revert WithdrawalAddressNotRecipient();
        if (amount == 0) revert AmountZero();
        if (amount > withdrawableAmountOf(id)) revert Overdraw();
        if (msg.value < minFeeWei) revert InsufficientFee(msg.value, minFeeWei);
        feesCollected += msg.value;
        s.withdrawn += amount;
        if (s.withdrawn >= s.deposited - s.refunded) {
            s.depleted = true;
            s.cancelable = false;
        }
        s.token.transfer(to, amount);
    }

    function renounce(uint256 id) external {
        Stream storage s = streams[id];
        if (msg.sender != s.sender) revert Unauthorized();
        if (!s.cancelable) revert NotCancelable();
        s.cancelable = false;
    }

    function cancel(uint256 id) external {
        Stream storage s = streams[id];
        if (msg.sender != s.sender) revert Unauthorized();
        if (!s.cancelable) revert NotCancelable();
        uint128 refund = s.deposited - _streamed(id);
        s.refunded = refund;
        s.canceled = true;
        s.cancelable = false;
        s.token.transfer(s.sender, refund);
    }

    function _update(address to, uint256 id, address auth) internal override returns (address) {
        address from = _ownerOf(id);
        if (from != address(0) && to != address(0) && !streams[id].transferable) revert NotTransferable(id);
        return super._update(to, id, auth);
    }

    // ISablierLockupMinimal views
    function isStream(uint256 id) external view returns (bool) {
        return id != 0 && id < nextStreamId;
    }

    function isCancelable(uint256 id) external view returns (bool) {
        return streams[id].cancelable;
    }

    function isTransferable(uint256 id) external view returns (bool) {
        return streams[id].transferable;
    }

    function isDepleted(uint256 id) external view returns (bool) {
        return streams[id].depleted;
    }

    function getSender(uint256 id) external view returns (address) {
        return streams[id].sender;
    }

    function getUnderlyingToken(uint256 id) external view returns (IERC20) {
        return streams[id].token;
    }

    function calculateMinFeeWei(uint256) external view returns (uint256) {
        return minFeeWei;
    }
}
