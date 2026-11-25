// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice The parts of Sablier Lockup v4.0 (SablierLockup, an ERC-721 where each NFT is a stream) that Cooldown
///         uses. Signatures and behaviour checked against sablier-labs/evm-monorepo, git tag "lockup at v4.0"
///         (`lockup/src/interfaces/ISablierLockup.sol`, `ISablierLockupState.sol`, `SablierLockup.sol`):
///         - `withdraw` is payable and requires `msg.value >= calculateMinFeeWei(streamId)`.
///         - When the caller is the stream's recipient (the NFT owner), `to` may be any address and no hook runs.
///         - A non-transferable stream's NFT can't change owner; `renounce` (sender only) makes a stream
///           non-cancelable forever.
interface ISablierLockupMinimal {
    // ERC-721
    function ownerOf(uint256 streamId) external view returns (address);
    function transferFrom(address from, address to, uint256 streamId) external;

    // State
    function isStream(uint256 streamId) external view returns (bool);
    function isCancelable(uint256 streamId) external view returns (bool);
    function isTransferable(uint256 streamId) external view returns (bool);
    function isDepleted(uint256 streamId) external view returns (bool);
    function getSender(uint256 streamId) external view returns (address);
    function getUnderlyingToken(uint256 streamId) external view returns (IERC20);
    function withdrawableAmountOf(uint256 streamId) external view returns (uint128);
    function calculateMinFeeWei(uint256 streamId) external view returns (uint256);

    // Actions
    function withdraw(uint256 streamId, address to, uint128 amount) external payable;
}
