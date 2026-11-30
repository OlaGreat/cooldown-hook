#!/usr/bin/env bash
# Writes frontend/public/deployments.json for a real network from deployments/<chainId>.json and
# deployments/<chainId>-demo.json. The dashboard then uses the browser wallet.
#
# Usage: script/frontend-config.sh <chainId> <rpc> <fromBlock> "<network name>"
# Base Sepolia: script/frontend-config.sh 84532 https://base-sepolia-rpc.publicnode.com 65605000 "Base Sepolia"
set -euo pipefail
cd "$(dirname "$0")/.."
CHAIN=$1 RPC=$2 FROM=$3 NAME=$4
# Uniswap v4 test router and StateView on Base Sepolia (checked on-chain 2026-11-25).
SWAP_ROUTER=${SWAP_ROUTER:-0x8b5bcc363dde2614281ad875bad385e0a785d3b9}
STATE_VIEW=${STATE_VIEW:-0x571291b572ed32ce6751a2cb2486ebee8defb9b4}
jq -n --slurpfile d "deployments/$CHAIN.json" --slurpfile m "deployments/$CHAIN-demo.json" \
  --arg rpc "$RPC" --arg swap "$SWAP_ROUTER" --arg sv "$STATE_VIEW" --argjson start "$FROM" --arg name "$NAME" '
  $d[0] + {demo: $m[0], rpc: $rpc, swapRouter: $swap, stateView: $sv, fromBlock: $start, network: $name}' \
  > frontend/public/deployments.json
echo "Wrote frontend/public/deployments.json ($NAME)"
