#!/usr/bin/env bash
# Local devnet for the frontend: an Anvil fork of Base Sepolia (real Uniswap v4 PoolManager, test routers and Sablier
# Lockup v4.0) under local chain ID 31337, with Cooldown deployed, a demo pool, and some activity:
#   - the demo Sablier stream enrolled through the adapter (plan 1, pace 1,000 CDT/day)
#   - a direct plan (plan 2, pace 2,000 CDT/day)
#   - cooling-off passed, both plans active, a rollover, and a few buys
# Writes frontend/public/deployments.json and frontend/src/abi/*.json. Leaves Anvil running until Ctrl+C.
#
# Usage: script/devnet.sh            (FORK_URL defaults to https://sepolia.base.org)
set -euo pipefail
cd "$(dirname "$0")/.."

RPC=http://127.0.0.1:8545
FORK_URL=${FORK_URL:-https://sepolia.base.org}
# Anvil's well-known test accounts (public keys for local use only).
INSIDER_PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
BUYER_PK=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d
KEEPER_PK=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
INSIDER=$(cast wallet address $INSIDER_PK)
BUYER=$(cast wallet address $BUYER_PK)

# Base Sepolia addresses (checked on-chain 2026-11-25).
POOL_MANAGER=0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408
SABLIER_LOCKUP=0xA65A1ecEf02C2B9BDc604951c6A6D02335D4532e
LIQUIDITY_ROUTER=0x37429cd17cb1454c34e7f50b09725202fd533039
SWAP_ROUTER=0x8b5bcc363dde2614281ad875bad385e0a785d3b9
STATE_VIEW=0x571291b572ed32ce6751a2cb2486ebee8defb9b4
MAX_PRICE=1461446703485210103287273052203988822378723970341

anvil --fork-url "$FORK_URL" --chain-id 31337 --port 8545 --silent &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null' EXIT
for _ in $(seq 1 60); do cast chain-id --rpc-url $RPC >/dev/null 2>&1 && break; sleep 1; done
[ "$(cast chain-id --rpc-url $RPC)" = "31337" ] || { echo "anvil did not start"; exit 1; }

send() { cast send "$@" --rpc-url $RPC >/dev/null; }
warp() { cast rpc evm_increaseTime "$1" --rpc-url $RPC >/dev/null; cast rpc evm_mine --rpc-url $RPC >/dev/null; }

START_BLOCK=$(cast block-number --rpc-url $RPC)
echo "deploying..."
POOL_MANAGER=$POOL_MANAGER SABLIER_LOCKUP=$SABLIER_LOCKUP \
  forge script script/DeployCooldown.s.sol --rpc-url $RPC --broadcast --private-key $INSIDER_PK >/dev/null
LIQUIDITY_ROUTER=$LIQUIDITY_ROUTER \
  forge script script/SetupDemo.s.sol --rpc-url $RPC --broadcast --private-key $INSIDER_PK >/dev/null

D=deployments/31337.json
M=deployments/31337-demo.json
HOOK=$(jq -r .hook $D); REG=$(jq -r .registry $D); AD=$(jq -r .adapter $D)
T=$(jq -r .token $M); Q=$(jq -r .quote $M); S=$(jq -r .streamId $M); T0=$(jq -r .tokenIsCurrency0 $M)
if [ "$T0" = "true" ]; then C0=$T; C1=$Q; else C0=$Q; C1=$T; fi
KEY="($C0,$C1,3000,60,$HOOK)"

echo "seeding activity..."
send $Q "transfer(address,uint256)" $BUYER 1000000000000000000000000 --private-key $INSIDER_PK
send $Q "approve(address,uint256)" $SWAP_ROUTER $MAX_PRICE --private-key $BUYER_PK
send $T "approve(address,uint256)" $SWAP_ROUTER $MAX_PRICE --private-key $BUYER_PK
warp 86400
FEE=$(cast call $SABLIER_LOCKUP "calculateMinFeeWei(uint256)(uint256)" $S --rpc-url $RPC | awk '{print $1}')
send $SABLIER_LOCKUP "approve(address,uint256)" $AD $S --private-key $INSIDER_PK
send $AD "enroll(uint256,(address,address,uint24,int24,address),uint128,(uint128,uint160,address))" \
  $S "$KEY" 400000000000000000000000 "(1000000000000000000000,0,$INSIDER)" --value $FEE --private-key $INSIDER_PK
send $T "approve(address,uint256)" $REG $MAX_PRICE --private-key $INSIDER_PK
send $REG "createPlan((address,address,uint24,int24,address),uint128,uint128,(uint128,uint160,address))" \
  "$KEY" 50000000000000000000000 200000000000000000000000 "(2000000000000000000000,0,$INSIDER)" --private-key $INSIDER_PK
warp 259200
send $REG "activate(uint256)" 1 --private-key $KEEPER_PK
send $REG "activate(uint256)" 2 --private-key $KEEPER_PK
NOW=$(cast block --rpc-url $RPC -f timestamp)
warp $(( (NOW / 86400 + 1) * 86400 - NOW + 60 ))
send $REG "rollover((address,address,uint24,int24,address))" "$KEY" --private-key $KEEPER_PK
for amt in 40000000000000000000 120000000000000000000 25000000000000000000; do
  send $SWAP_ROUTER "swap((address,address,uint24,int24,address),(bool,int256,uint160),(bool,bool),bytes)" \
    "$KEY" "($( [ "$T0" = "true" ] && echo false || echo true ),-$amt,$( [ "$T0" = "true" ] && echo $MAX_PRICE || echo 4295128740 ))" "(false,false)" 0x \
    --private-key $BUYER_PK
  warp 300
done

echo "writing frontend config and ABIs..."
mkdir -p frontend/public frontend/src/abi
for c in CooldownHook PlanRegistry SablierAdapter; do jq .abi out/$c.sol/$c.json > frontend/src/abi/$c.json; done
jq .abi out/PoolSwapTest.sol/PoolSwapTest.json > frontend/src/abi/PoolSwapTest.json
jq -n --slurpfile d $D --slurpfile m $M \
  --arg rpc $RPC --arg swap $SWAP_ROUTER --arg sv $STATE_VIEW --argjson start $START_BLOCK \
  --arg ipk $INSIDER_PK --arg bpk $BUYER_PK --arg kpk $KEEPER_PK '
  $d[0] + {demo: $m[0], rpc: $rpc, swapRouter: $swap, stateView: $sv, fromBlock: $start, network: "Local (fork of Base Sepolia)",
           devAccounts: {Insider: $ipk, Buyer: $bpk, Keeper: $kpk}}' > frontend/public/deployments.json

echo
echo "Devnet ready on $RPC (chain 31337). Frontend: cd frontend && pnpm install && pnpm dev"
echo "Ctrl+C stops Anvil."
wait $ANVIL
