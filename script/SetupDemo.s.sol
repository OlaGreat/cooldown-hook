// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {PlanRegistry} from "../src/PlanRegistry.sol";

/// @dev Sablier Lockup v4.0 linear-stream creation, copied from its source (sablier-labs/evm-monorepo, tag
///      "lockup at v4.0": SablierLockupLinear.createWithDurationsLL and the Lockup / LockupLinear types).
struct CreateWithDurations {
    address sender;
    address recipient;
    uint128 depositAmount;
    IERC20 token;
    bool cancelable;
    bool transferable;
    string shape;
}

struct UnlockAmounts {
    uint128 start;
    uint128 cliff;
}

struct Durations {
    uint40 cliff;
    uint40 total;
}

interface ISablierLockupLinearCreate {
    function createWithDurationsLL(
        CreateWithDurations calldata params,
        UnlockAmounts calldata unlockAmounts,
        uint40 granularity,
        Durations calldata durations
    ) external payable returns (uint256 streamId);
}

/// @notice Testnet demo on top of DeployCooldown: two demo tokens, a Cooldown pool seeded with liquidity, registered
///         with the registry, the deployer and the adapter approved as insiders, and (if Sablier is deployed) a
///         non-cancelable, transferable 90-day vesting stream of the demo token to the deployer, ready to enroll.
///         Needs the deployer to still be the registry admin. Results go to deployments/<chainId>-demo.json.
///
/// Environment:
///   LIQUIDITY_ROUTER  Uniswap's PoolModifyLiquidityTest on this chain (Base Sepolia:
///                     0x37429cd17cb1454c34e7f50b09725202fd533039, checked on-chain 2026-11-25)
contract SetupDemo is Script {
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function run() external {
        string memory d =
            vm.readFile(string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json"));
        IPoolManager pm = IPoolManager(vm.parseJsonAddress(d, ".poolManager"));
        CooldownHook hook = CooldownHook(payable(vm.parseJsonAddress(d, ".hook")));
        PlanRegistry reg = PlanRegistry(vm.parseJsonAddress(d, ".registry"));
        address adapter = vm.parseJsonAddress(d, ".adapter");
        address lockup = vm.parseJsonAddress(d, ".sablierLockup");
        PoolModifyLiquidityTest router = PoolModifyLiquidityTest(vm.envAddress("LIQUIDITY_ROUTER"));
        require(address(router.manager()) == address(pm), "LIQUIDITY_ROUTER is for another PoolManager");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        require(reg.owner() == deployer, "the deployer must be the registry admin");

        MockERC20 token = new MockERC20("Cooldown Demo Token", "CDT", 18);
        MockERC20 usd = new MockERC20("Cooldown Demo USD", "dUSD", 18);
        token.mint(deployer, 10_000_000e18);
        usd.mint(deployer, 10_000_000e18);

        bool tokenIs0 = address(token) < address(usd);
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(tokenIs0 ? address(token) : address(usd)),
            currency1: Currency.wrap(tokenIs0 ? address(usd) : address(token)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        pm.initialize(key, SQRT_PRICE_1_1);

        token.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
        router.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -6000, tickUpper: 6000, liquidityDelta: 1e24, salt: 0}), ""
        );
        hook.increaseObservationCardinalityNext(100, key.toId());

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
        reg.setInsider(key, deployer, true);
        if (adapter != address(0)) reg.setInsider(key, adapter, true);

        uint256 streamId;
        if (lockup != address(0)) {
            token.approve(lockup, type(uint256).max);
            CreateWithDurations memory params = CreateWithDurations({
                sender: deployer,
                recipient: deployer,
                depositAmount: 100_000e18,
                token: IERC20(address(token)),
                cancelable: false,
                transferable: true,
                shape: "linear"
            });
            UnlockAmounts memory unlocks = UnlockAmounts({start: 0, cliff: 0});
            Durations memory durations = Durations({cliff: 0, total: 90 days});
            ISablierLockupLinearCreate sablier = ISablierLockupLinearCreate(lockup);
            streamId = sablier.createWithDurationsLL(params, unlocks, 0, durations);
        }
        vm.stopBroadcast();

        string memory j = "demo";
        vm.serializeAddress(j, "token", address(token));
        vm.serializeAddress(j, "quote", address(usd));
        vm.serializeBool(j, "tokenIsCurrency0", tokenIs0);
        vm.serializeBytes32(j, "poolId", PoolId.unwrap(key.toId()));
        vm.serializeUint(j, "fee", key.fee);
        vm.serializeInt(j, "tickSpacing", key.tickSpacing);
        string memory out = vm.serializeUint(j, "streamId", streamId);
        vm.writeJson(out, string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), "-demo.json"));

        console2.log("demo token", address(token));
        console2.log("demo quote", address(usd));
        console2.log("stream id ", streamId);
    }
}
