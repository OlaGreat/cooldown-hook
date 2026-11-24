"""Step 6: hand-check the largest classified outflows against the raw receipts.

For each transaction: who it was sent to, every transfer of the token, which contracts emitted
Uniswap Swap events, and the verified contract name (Etherscan) of every token destination.
"""

import collections
import csv
import sys

from lib import HERE, etherscan, rpc_batch
from s4_trace import T_SWAP_V2, T_SWAP_V3, T_SWAP_V4, T_TRANSFER, TAGS, topic_addr

SWAPS = {T_SWAP_V2: "v2 Swap", T_SWAP_V3: "v3 Swap", T_SWAP_V4: "v4 Swap"}
_names = {}


def name(a):
    if a not in _names:
        r = etherscan({"module": "contract", "action": "getsourcecode", "address": a})
        n = (r[0].get("ContractName") if r else "") or ""
        tag = TAGS.get(a, "")
        _names[a] = " / ".join(x for x in (tag, n) if x) or "(no tag, unverified or EOA)"
    return _names[a]


def show(tx, token, sym):
    rcpt, txo = rpc_batch([("eth_getTransactionReceipt", [tx]), ("eth_getTransactionByHash", [tx])])
    print(f"\n{tx}  ({sym})\n  tx to: {txo['to']}  [{name(txo['to'].lower())}]")
    for lg in rcpt["logs"]:
        if not lg["topics"]:
            continue
        t0 = lg["topics"][0]
        if t0 == T_TRANSFER and lg["address"].lower() == token and len(lg["topics"]) == 3:
            frm, to = topic_addr(lg["topics"][1]), topic_addr(lg["topics"][2])
            print(f"  {sym} {frm[:10]}… -> {to}  [{name(to)}]")
        elif t0 in SWAPS:
            print(f"  {SWAPS[t0]} emitted by {lg['address'].lower()}")


def main(cats, n):
    rows = list(csv.DictReader(open(HERE / "results" / "outflows.csv")))
    for cat in cats:
        agg = collections.defaultdict(float)
        for r in rows:
            if r["group"] == "vesting" and r["category"] == cat:
                agg[(r["outflow_tx"], r["token"], r["symbol"])] += float(r["usd"])
        print(f"\n===== {cat}: top {n} transactions =====")
        for (tx, token, sym), usd in sorted(agg.items(), key=lambda kv: -kv[1])[:n]:
            print(f"--- ${usd:,.0f}", end="")
            show(tx, token, sym)


if __name__ == "__main__":
    main(sys.argv[1], int(sys.argv[2]))
