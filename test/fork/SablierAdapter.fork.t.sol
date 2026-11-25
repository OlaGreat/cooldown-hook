// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CooldownHook} from "../../src/CooldownHook.sol";
import {PlanRegistry} from "../../src/PlanRegistry.sol";
import {SablierAdapter} from "../../src/SablierAdapter.sol";
import {ISablierLockupMinimal} from "../../src/interfaces/ISablierLockupMinimal.sol";

/// @notice The adapter against the real Sablier Lockup v4.0 and the real Uniswap v4 PoolManager on Base, with a real,
///         live vesting stream. Skipped unless BASE_RPC_URL is set (an archive node: the fork is pinned to a block).
///         Run: BASE_RPC_URL=... forge test --match-path test/fork/*
contract SablierAdapterForkTest is Test {
    // Base mainnet. Lockup v4.0 checked on-chain (name, nextStreamId); PoolManager is Uniswap v4's.
    ISablierLockupMinimal constant LOCKUP = ISablierLockupMinimal(0xc19a09A66887017F603E5dF420ed3Cb9a5c07C0A);
    IPoolManager constant MANAGER = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
    address constant WETH = 0x4200000000000000000000000000000000000006;
    // A live stream at FORK_BLOCK: VLTR token, linear, non-cancelable, transferable, vesting until 2027-10-29.
    uint256 constant STREAM = 1370;
    address constant STREAM_TOKEN = 0x9c41c64E6699F2e8d1c599f31469c75831F0cD7B; // the stream's token (VLTR)
    uint256 constant FORK_BLOCK = 62_066_000;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    CooldownHook hook;
    PlanRegistry reg;
    SablierAdapter adapter;
    PoolKey key;
    address insider;
    address payout = makeAddr("payout");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);

        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
        );
        address payable hookAddr = payable(address(flags ^ (uint160(0x4444) << 144)));
        deployCodeTo(
            "CooldownHook.sol:CooldownHook", abi.encode(MANAGER, int24(9116), uint64(1 days), address(this)), hookAddr
        );
        hook = CooldownHook(hookAddr);
        reg = new PlanRegistry(hook, 3 days, address(this));
        hook.transferOwnership(address(reg));

        bool tokenIs0 = STREAM_TOKEN < WETH;
        key = PoolKey({
            currency0: Currency.wrap(tokenIs0 ? STREAM_TOKEN : WETH),
            currency1: Currency.wrap(tokenIs0 ? WETH : STREAM_TOKEN),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(hookAddr)
        });
        MANAGER.initialize(key, SQRT_PRICE_1_1);
        reg.registerPool(
            key,
            CooldownHook.PoolConfig({
                enabled: true,
                tokenIsCurrency0: tokenIs0,
                fillBps: 3000,
                maxPremiumBps: 0,
                twapWindow: 600,
                blockCap: type(uint128).max,
                floorSqrtPriceX96: 0
            }),
            0
        );
        adapter = new SablierAdapter(LOCKUP, reg);
        insider = LOCKUP.ownerOf(STREAM);
        reg.setInsider(key, address(adapter), true);
        reg.setInsider(key, insider, true);
        vm.deal(insider, 1 ether);
    }

    function _terms() internal view returns (PlanRegistry.Terms memory) {
        return PlanRegistry.Terms({maxPerDay: 1_000e18, minSqrtPriceX96: 0, payout: payout});
    }

    function test_Fork_RealStream_EnrollPullExit() public {
        // The stream is what we expect at this block.
        assertFalse(LOCKUP.isCancelable(STREAM));
        assertTrue(LOCKUP.isTransferable(STREAM));
        assertEq(address(LOCKUP.getUnderlyingToken(STREAM)), STREAM_TOKEN);
        uint128 vested = LOCKUP.withdrawableAmountOf(STREAM);
        assertGt(vested, 0);
        uint256 fee = LOCKUP.calculateMinFeeWei(STREAM);
        IERC20 streamToken = IERC20(STREAM_TOKEN);
        uint256 insiderBefore = streamToken.balanceOf(insider);

        // Enroll: the NFT moves to the adapter and everything vested so far goes into a plan.
        vm.startPrank(insider);
        (bool ok,) = address(LOCKUP).call(abi.encodeWithSignature("approve(address,uint256)", address(adapter), STREAM));
        assertTrue(ok);
        adapter.enroll{value: fee}(STREAM, key, 0, _terms());
        vm.stopPrank();
        assertEq(LOCKUP.ownerOf(STREAM), address(adapter));
        uint256 planId = adapter.getEnrollment(STREAM).planId;
        assertEq(reg.getPlan(planId).amount, vested, "the plan got exactly what had vested");
        assertEq(streamToken.balanceOf(insider), insiderBefore, "nothing reached the insider's wallet");
        assertEq(streamToken.balanceOf(address(reg)), vested);

        // The insider can no longer withdraw from the stream themselves.
        vm.prank(insider);
        vm.expectRevert();
        LOCKUP.withdraw{value: fee}(STREAM, insider, 1);

        // Later, anyone can pull the newly vested tokens into the plan. (This stream may unlock in steps, so move
        // forward until something more has vested.)
        uint128 more;
        for (uint256 d; d < 60 && more == 0; d++) {
            vm.warp(block.timestamp + 1 days);
            more = LOCKUP.withdrawableAmountOf(STREAM);
        }
        assertGt(more, 0, "more vested within 60 days");
        adapter.pull{value: LOCKUP.calculateMinFeeWei(STREAM)}(STREAM);
        assertEq(reg.getPlan(planId).amount, uint256(vested) + more);

        // Exit after the notice: tokens and the stream go back to the insider.
        vm.prank(insider);
        adapter.noticeExit(STREAM);
        vm.warp(block.timestamp + 3 days);
        vm.prank(insider);
        adapter.exit(STREAM);
        assertEq(LOCKUP.ownerOf(STREAM), insider, "stream handed back");
        assertEq(streamToken.balanceOf(insider) - insiderBefore, uint256(vested) + more, "every pulled token returned");
    }
}
