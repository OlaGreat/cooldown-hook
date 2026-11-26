// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {CooldownHook} from "../src/CooldownHook.sol";
import {PlanRegistry} from "../src/PlanRegistry.sol";
import {SablierAdapter} from "../src/SablierAdapter.sol";
import {ISablierLockupMinimal} from "../src/interfaces/ISablierLockupMinimal.sol";

/// @notice Deploys CooldownHook (at a CREATE2 address carrying its permission flags), PlanRegistry and, if a Sablier
///         Lockup address is given, SablierAdapter. The hook is handed to the registry. Addresses are written to
///         deployments/<chainId>.json.
///
/// Environment:
///   POOL_MANAGER    Uniswap v4 PoolManager (required)
///   SABLIER_LOCKUP  Sablier Lockup v4.0 (optional; no adapter without it)
///   COOLING_OFF     seconds, default 3 days
///   EPOCH_LENGTH    seconds, default 1 day
///   OWNER           final registry admin, default the deployer (keep the default to run SetupDemo next)
///
/// Base Sepolia (84532), addresses checked on-chain 2026-11-25:
///   POOL_MANAGER=0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408 SABLIER_LOCKUP=0xA65A1ecEf02C2B9BDc604951c6A6D02335D4532e \
///   forge script script/DeployCooldown.s.sol --rpc-url https://sepolia.base.org --broadcast --account <keystore>
contract DeployCooldown is Script {
    uint160 constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );
    int24 constant MAX_ABS_TICK_DELTA = 9116; // BaseOracleHook's truncated series (not used by the fill logic)

    function run() external returns (CooldownHook hook, PlanRegistry reg, SablierAdapter adapter) {
        IPoolManager pm = IPoolManager(vm.envAddress("POOL_MANAGER"));
        address lockup = vm.envOr("SABLIER_LOCKUP", address(0));
        uint64 coolingOff = uint64(vm.envOr("COOLING_OFF", uint256(3 days)));
        uint64 epochLength = uint64(vm.envOr("EPOCH_LENGTH", uint256(1 days)));
        require(address(pm).code.length > 0, "POOL_MANAGER has no code on this chain");
        require(lockup == address(0) || lockup.code.length > 0, "SABLIER_LOCKUP has no code on this chain");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        address owner = vm.envOr("OWNER", deployer);

        bytes memory args = abi.encode(pm, MAX_ABS_TICK_DELTA, epochLength, deployer);
        (address predicted, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, FLAGS, type(CooldownHook).creationCode, args);
        hook = new CooldownHook{salt: salt}(pm, MAX_ABS_TICK_DELTA, epochLength, deployer);
        require(address(hook) == predicted, "hook address mismatch");

        reg = new PlanRegistry(hook, coolingOff, deployer);
        hook.transferOwnership(address(reg));
        if (lockup != address(0)) adapter = new SablierAdapter(ISablierLockupMinimal(lockup), reg);
        if (owner != deployer) reg.transferOwnership(owner);
        vm.stopBroadcast();

        string memory j = "deploy";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeAddress(j, "poolManager", address(pm));
        vm.serializeAddress(j, "sablierLockup", lockup);
        vm.serializeAddress(j, "hook", address(hook));
        vm.serializeAddress(j, "registry", address(reg));
        vm.serializeAddress(j, "adapter", address(adapter));
        vm.serializeUint(j, "coolingOff", coolingOff);
        vm.serializeUint(j, "epochLength", epochLength);
        string memory out = vm.serializeAddress(j, "registryOwner", owner);
        vm.writeJson(out, _path());

        console2.log("CooldownHook  ", address(hook));
        console2.log("PlanRegistry  ", address(reg));
        console2.log("SablierAdapter", address(adapter));
    }

    function _path() internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json");
    }
}
