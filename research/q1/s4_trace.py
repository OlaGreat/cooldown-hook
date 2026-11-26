"""Step 4: follow withdrawn tokens for 30 days (max 2 steps) and classify each outflow (rules in METHOD.md).

Categories: U Uniswap swap | D other on-chain sale for ETH/cash-like | X exchange | M market maker/OTC
            B bridged/burned | C into a contract | W unlabelled wallet incl. Safe multisigs (followed one more step) | H held
"""

import collections
import re
import sqlite3
import sys
import urllib.request

from lib import CACHE, CHAIN, _rpc_cache, _rpc_key, LOG_STEP, block_ts, cached_json, etherscan, flush_rpc_cache, get_logs, last_block_at, BASE_DATA_END, rpc_batch, save_json

DAY = 86400


def window_end(lot) -> int:
    """Last block of a lot's 30-day follow-up. Base: found from the timestamp (block time changed 2026-11-05)."""
    if CHAIN == "base":
        return min(last_block_at(lot["ts"] + WINDOW), BASE_DATA_END)
    return lot["block"] + BLOCKS_30D
WINDOW = 30 * DAY
if CHAIN == "ethereum":
    BLOCKS_30D = 30 * 7200 + 2000  # ~12s blocks, plus margin; the 30-day check itself uses timestamps
    UNI_V2_FACTORY = "0x5c69bee701ef814a2b6a3edd4b1652cb9cc5aa6f"
    UNI_V3_FACTORY = "0x1f98431c8ad98523631ae4a59f267346ea31f984"
    UNI_V4_POOLMANAGER = "0x000000000004444c5dc75cb358380d2e3de08a90"
else:
    BLOCKS_30D = None  # Base: block time changed on 2026-11-05, so windows end at a timestamp (see `window_end`)
    # Source: Uniswap docs deployment pages (Base), fetched 2026-11-23. Checked on-chain the same day: the v2 and v3
    # factories return the WETH/USDC pool and that pool's factory() returns them; PoolManager emits v4 Swap events.
    UNI_V2_FACTORY = "0x8909dc15e40173ff4699343b6eb8132c65e18ec6"
    UNI_V3_FACTORY = "0x33128a8fc17869897dce68ed026d694621f6fdfd"
    UNI_V4_POOLMANAGER = "0x498581ff718922c3f8e6a244956af099b2652b2b"

T_TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
T_SWAP_V2 = "0xd78ad95fa46c994b6551d0da85fc275fe613ce37657fb8d5e3d130840159d822"
T_SWAP_V3 = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
T_SWAP_V4 = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
T_WETH_WITHDRAWAL = "0x7fcf532c15f0a6db0bd6d0e038bea71d30d808c7d98cb3bf7268a95bf5081b65"

SEL_FACTORY, SEL_TOKEN0, SEL_TOKEN1, SEL_FEE = "0xc45a0155", "0x0dfe1681", "0xd21220a7", "0xddca3f43"
SEL_GETPAIR, SEL_GETPOOL = "0xe6a43905", "0x1698ee82"

# "Cash-like" assets for rule D (Ethereum mainnet token addresses, lower-case).
CASH = {
    "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2": "WETH",
    "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48": "USDC",
    "0xdac17f958d2ee523a2206206994597c13d831ec7": "USDT",
    "0x6b175474e89094c44da98b954eedeac495271d0f": "DAI",
    "0xdc035d45d973e3ec169d2276ddab16f1e407384f": "USDS",
    "0x4c9edd5852cd905f086c759e8383e09bff1e68b3": "USDe",
    "0x2260fac5e5542a773aa44fbcfedf7c193bc2c599": "WBTC",
    "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf": "cbBTC",
    "0x853d955acef822db058eb8505911ed77f175b99e": "FRAX",
    "0x6c3ea9036406852006290770bedfcaba0e23a0e8": "PYUSD",
    "0x40d16fc0246ad3160ccc09b8d0d3a2cd28ae6c2f": "GHO",
    "0xf939e0a03fb07f59a73314e73794be0e57ac1b4e": "crvUSD",
    "0xae7ab96520de3a18e5e111b5eaab095312d7fe84": "stETH",
    "0x7f39c581f595b53c5cb19bd0b3f8da6c935e2ca0": "wstETH",
    "0x8292bb45bf1ee4d140127049757c2e0ff06317ed": "RLUSD",
}
if CHAIN == "base":
    # The Ethereum list's assets that Uniswap's default token list has on Base (fetched 2026-11-23), plus USDbC
    # (bridged USDC) and cbETH (staked ETH, Base's counterpart of stETH).
    CASH = {
        "0x4200000000000000000000000000000000000006": "WETH",
        "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913": "USDC",
        "0xd9aaec86b65d86f6a7b5b1b0c42ffa531710b6ca": "USDbC",
        "0xfde4c96c8593536e31f229ea8f37b2ada2699bb2": "USDT",
        "0x50c5725949a6f0c72e6c4a641f24049a917db0cb": "DAI",
        "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf": "cbBTC",
        "0x2ae3f1ec7f1f5012cfeab0185bfc7aa3cf0dec22": "cbETH",
    }

EXCHANGES = (
    "binance coinbase okx okex bybit kraken bitget gate gate.io kucoin htx huobi mexc crypto.com bitfinex upbit "
    "bithumb gemini bitstamp deribit bitvavo bitpanda poloniex bingx lbank whitebit coinex korbit coinone robinhood "
    "bitmart phemex xt.com hotbit ascendex bitkub indodax wazirx"
).split()
MARKET_MAKERS = [
    "wintermute", "jump", "gsr", "amber", "cumberland", "dwf", "flowdesk", "b2c2", "falconx", "galaxy digital",
    "selini", "auros", "keyrock", "kronos", "qcp", "alameda", "presto", "gravity team", "laser digital", "abraxas",
]  # fmt: skip
RE_EX = re.compile(r"^(" + "|".join(re.escape(e) for e in EXCHANGES) + r")\b", re.I)
RE_MM = re.compile(r"^(" + "|".join(re.escape(m) for m in MARKET_MAKERS) + r")\b", re.I)
# Tags that start with an exchange/MM name but are NOT its wallets (hackers' wallets, contracts, etc.)
RE_NOT_WALLET = re.compile(
    r"exploit|hack|attacker|phish|scam|dex|router|deployer|token|nft|mining pool|commerce|aggregator|bridge|contract",
    re.I,
)

LABELS_URL = "https://github.com/dawsbot/eth-labels/raw/3446e22d803b399aae93945ddbdd474c8d60297b/data/db.sqlite3"


# ---------------- labels ----------------
def load_labels():
    f = CACHE / "eth_labels_3446e22d.sqlite3"
    if not f.exists():
        urllib.request.urlretrieve(LABELS_URL, f)
    db = sqlite3.connect(f"file:{f}?mode=ro", uri=True)
    tags = {}
    chain_id = 1 if CHAIN == "ethereum" else 8453
    q = "select lower(address), name_tag from accounts where chain_id = ? and name_tag is not null"
    for addr, tag in db.execute(q, (chain_id,)):
        tags[addr] = tag
    return tags


TAGS = load_labels()


def label_class(addr):
    tag = TAGS.get(addr)
    if not tag:
        return None, None
    if RE_NOT_WALLET.search(tag):
        return None, tag
    if RE_MM.search(tag):
        return "M", tag
    if RE_EX.search(tag):
        return "X", tag
    return None, tag


# ---------------- on-chain helpers (cached) ----------------
_code, _uni = {}, {}


def prefetch_code(addrs):
    addrs = [a for a in set(addrs) if a not in _code]
    res = rpc_batch([("eth_getCode", [a, "latest"]) for a in addrs])
    for a, r in zip(addrs, res):
        _code[a] = (r or "0x") not in ("0x", "0x0")


def is_contract(a):
    if a not in _code:
        prefetch_code([a])
    return _code[a]


_walletlike = {}
SEL_GET_THRESHOLD = "0xe75235b8"  # Safe multisig getThreshold()


def is_wallet_contract(a):
    """Safe multisig (answers getThreshold() with a 32-byte value) or EIP-7702 delegated EOA (code 0xef0100...)."""
    if a in _walletlike:
        return _walletlike[a]
    plain = ("eth_call", [{"to": a, "data": SEL_GET_THRESHOLD}, "latest"])
    # New lookups are gas-capped: a Safe answers in a few thousand gas, while some contracts' fallbacks spin until
    # the node's 5 s timeout. Answers already cached from uncapped calls are reused as they are.
    call = plain if _rpc_key(*plain) in _rpc_cache else ("eth_call", [{"to": a, "data": SEL_GET_THRESHOLD, "gas": "0x186a0"}, "latest"])
    code, thr = rpc_batch([("eth_getCode", [a, "latest"]), call])
    ok = bool(code and code.startswith("0xef0100")) or bool(thr and len(thr) == 66 and int(thr, 16) > 0)
    _walletlike[a] = ok
    return ok


def is_uniswap_pool(a):
    """True only if the address is a pool that the official v2/v3 factory itself returns (spoof-proof)."""
    if a in _uni:
        return _uni[a]
    ok = False
    if a == UNI_V4_POOLMANAGER:
        ok = True
    elif is_contract(a):
        f, t0, t1, fee = rpc_batch(
            [("eth_call", [{"to": a, "data": s}, "latest"]) for s in (SEL_FACTORY, SEL_TOKEN0, SEL_TOKEN1, SEL_FEE)]
        )
        fac = ("0x" + f[-40:]) if f and len(f) >= 66 else None
        if fac in (UNI_V2_FACTORY, UNI_V3_FACTORY) and t0 and t1 and len(t0) >= 66 and len(t1) >= 66:
            a0, a1 = t0[-40:], t1[-40:]
            if fac == UNI_V2_FACTORY:
                data = SEL_GETPAIR + a0.rjust(64, "0") + a1.rjust(64, "0")
            else:
                if not fee or len(fee) < 66:
                    _uni[a] = False
                    return False
                data = SEL_GETPOOL + a0.rjust(64, "0") + a1.rjust(64, "0") + fee[2:].rjust(64, "0")[-64:]
            (back,) = rpc_batch([("eth_call", [{"to": fac, "data": data}, "latest"])])
            ok = bool(back) and ("0x" + back[-40:]) == a
    _uni[a] = ok
    return ok


def topic_addr(t):
    return "0x" + t[-40:]


_receipts = {}


def prefetch_receipts(hashes):
    hs = [h for h in set(hashes) if h not in _receipts]
    res = rpc_batch([("eth_getTransactionReceipt", [h]) for h in hs], chunk=25)
    for h, r in zip(hs, res):
        _receipts[h] = r


def received_eth(tx, wallet):
    if CHAIN == "base":  # internal ETH transfers from the transaction trace (what Etherscan's txlistinternal lists)
        (tr,) = rpc_batch([("trace_transaction", [tx])])
        return any(
            (a := t.get("action", {})).get("to", "").lower() == wallet and int(a.get("value", "0x0"), 16) > 0
            for t in tr or []
        )
    rows = etherscan({"module": "account", "action": "txlistinternal", "txhash": tx})
    return any(r.get("to", "").lower() == wallet and int(r.get("value", "0")) > 0 for r in rows or [])


_cls = {}
MAX_HOPS = 4  # onward transfers to follow; the deepest checked case (1inch executor -> Universal Router -> PoolManager) needs 3


def classify(tx, wallet, token, dest):
    """Category for one outflow of `token` from `wallet` (to `dest`) in transaction `tx`."""
    k = (tx, wallet, token, dest)
    if k in _cls:
        return _cls[k]
    if tx not in _receipts:
        prefetch_receipts([tx])
    rc = _receipts[tx]
    if rc is None:
        raise RuntimeError(f"no receipt for {tx}")
    logs = rc["logs"]
    swap_emitters = {l["address"].lower() for l in logs if l["topics"] and l["topics"][0] in (T_SWAP_V2, T_SWAP_V3)}
    v4_swap = any(
        l["address"].lower() == UNI_V4_POOLMANAGER and l["topics"] and l["topics"][0] == T_SWAP_V4 for l in logs
    )
    moves = [
        (topic_addr(l["topics"][1]), topic_addr(l["topics"][2]))
        for l in logs
        if l["address"].lower() == token and l["topics"] and l["topics"][0] == T_TRANSFER and len(l["topics"]) == 3
    ]
    # Follow the wallet's own tokens: start at its destination and follow the token onward through non-wallet
    # contracts (routers, aggregators, CoW settlement). A wallet transfer that merely shares a transaction with
    # someone else's swap (e.g. a fee-on-transfer token's own swap-back) does not count.
    venue = is_contract(dest) and not is_wallet_contract(dest)
    reached, frontier = {dest}, ([dest] if venue else [])
    for _ in range(MAX_HOPS):
        nxt = []
        for f, t in moves:
            if f in frontier and t not in reached and is_contract(t) and not is_wallet_contract(t):
                reached.add(t)
                nxt.append(t)
        frontier = nxt
    # U: the wallet's tokens reached a verified Uniswap pool that emitted Swap (or PoolManager with a v4 Swap)
    for d in reached if venue else ():
        if d == UNI_V4_POOLMANAGER and v4_swap:
            return _cls.setdefault(k, ("U", "v4"))
        if d in swap_emitters and is_uniswap_pool(d):
            return _cls.setdefault(k, ("U", d))
    # D: sent to a (non-wallet) contract, and the wallet received ETH or a cash-like asset in the same tx
    cash_in = [] if not venue else [
        CASH[l["address"].lower()]
        for l in logs
        if l["address"].lower() in CASH
        and l["topics"]
        and l["topics"][0] == T_TRANSFER
        and len(l["topics"]) == 3
        and topic_addr(l["topics"][2]) == wallet
    ]
    if cash_in:
        return _cls.setdefault(k, ("D", cash_in[0]))
    if venue and any(l["topics"] and l["topics"][0] == T_WETH_WITHDRAWAL for l in logs) and received_eth(tx, wallet):
        return _cls.setdefault(k, ("D", "ETH"))
    # X / M by label
    c, tag = label_class(dest)
    if c:
        return _cls.setdefault(k, (c, tag))
    if dest == "0x0000000000000000000000000000000000000000" or (tag and re.search(r"bridge|gateway", tag, re.I)):
        return _cls.setdefault(k, ("B", tag or "burn/bridge-out"))
    if is_contract(dest) and not is_wallet_contract(dest):
        return _cls.setdefault(k, ("C", f"{dest} {tag or ''}".strip()))
    return _cls.setdefault(k, ("W", tag or ""))


# ---------------- transfers ----------------
def token_transfers(wallet, token, lo, hi):
    rows, start = [], lo
    while True:
        r = etherscan(
            {
                "module": "account",
                "action": "tokentx",
                "contractaddress": token,
                "address": wallet,
                "startblock": start,
                "endblock": hi,
                "sort": "asc",
                "page": 1,
                "offset": 10000,
            }
        )
        rows += r
        if len(r) < 10000:
            break
        start = int(r[-1]["blockNumber"])  # continue from last block (dupes removed below)
    seen, out = set(), []
    for x in rows:
        k = (x["hash"], x["from"], x["to"], x["value"], x.get("logIndex"))
        if k not in seen:
            seen.add(k)
            out.append(x)
    return out


def base_outflows(wallet, token, lots):
    """Base: the wallet's outgoing transfers of `token` inside any lot's 30-day window, from raw Transfer logs."""
    spans = sorted((l["block"], window_end(l)) for l in lots)
    merged = []
    for a, b in spans:
        if merged and a <= merged[-1][1] + 1:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    topics = [T_TRANSFER, "0x" + wallet[2:].rjust(64, "0")]
    rows, seen = [], set()
    for a, b in merged:
        for l in get_logs(token, topics, a, b):
            if len(l["topics"]) != 3 or (l["transactionHash"], l["logIndex"]) in seen:
                continue
            seen.add((l["transactionHash"], l["logIndex"]))
            blk = int(l["blockNumber"], 16)
            rows.append(
                {
                    "hash": l["transactionHash"],
                    "from": topic_addr(l["topics"][1]),
                    "to": topic_addr(l["topics"][2]),
                    "value": str(int(l["data"][2:66] or "0", 16)),
                    "blockNumber": str(blk),
                    "timeStamp": str(block_ts(blk)),
                    "logIndex": int(l["logIndex"], 16),
                }
            )
    rows.sort(key=lambda r: (int(r["blockNumber"]), r["logIndex"]))
    return rows


GROUP = 500  # wallets per log query (the node accepted 1,000; results matched single-wallet queries)


def base_group_outflows(token, children):
    """Base, second step: outgoing transfers of `token` for many wallets at once. For each 50,000-block slice, ask for
    the wallets whose 30-day windows overlap it, up to 500 wallets per query. Returns {wallet: rows}."""
    active = collections.defaultdict(set)
    for w, ls in children.items():
        for l in ls:
            a = l["block"] - l["block"] % LOG_STEP
            while a <= window_end(l):
                active[a].add(w)
                a += LOG_STEP
    calls = []
    for a in sorted(active):
        ws = sorted(active[a])
        for i in range(0, len(ws), GROUP):
            pads = ["0x" + w[2:].rjust(64, "0") for w in ws[i : i + GROUP]]
            calls.append(
                ("eth_getLogs", [{"address": token, "topics": [T_TRANSFER, pads], "fromBlock": hex(a), "toBlock": hex(a + LOG_STEP - 1)}])
            )
    rows, seen = collections.defaultdict(list), set()
    for res in rpc_batch(calls):
        for l in res:
            if len(l["topics"]) != 3 or (l["transactionHash"], l["logIndex"]) in seen:
                continue
            seen.add((l["transactionHash"], l["logIndex"]))
            frm, blk = topic_addr(l["topics"][1]), int(l["blockNumber"], 16)
            if frm not in children:
                continue
            rows[frm].append(
                {
                    "hash": l["transactionHash"],
                    "from": frm,
                    "to": topic_addr(l["topics"][2]),
                    "value": str(int(l["data"][2:66] or "0", 16)),
                    "blockNumber": str(blk),
                    "timeStamp": str(block_ts(blk)),
                    "logIndex": int(l["logIndex"], 16),
                }
            )
    for w in rows:
        rows[w].sort(key=lambda r: (int(r["blockNumber"]), r["logIndex"]))
    return rows


def run_wallet(wallet, token, lots, hop, out, pre_rows=None):
    """FIFO-attribute the wallet's outflows to lots inside their 30-day windows; write category amounts to `out`."""
    lots.sort(key=lambda l: (l["block"], l["ts"]))
    lo = lots[0]["block"]
    hi = max(window_end(l) for l in lots)
    if pre_rows is not None:
        transfers = pre_rows
    elif CHAIN == "base":
        transfers = base_outflows(wallet, token, lots)
    else:
        transfers = token_transfers(wallet, token, lo, hi)
    rows = [r for r in transfers if r["from"].lower() == wallet and r["to"].lower() != wallet and int(r["value"]) > 0]
    prefetch_receipts([r["hash"] for r in rows])
    prefetch_code([r["to"].lower() for r in rows])
    children = collections.defaultdict(list)
    for r in rows:
        b, ts, amt = int(r["blockNumber"]), int(r["timeStamp"]), int(r["value"])
        dest = r["to"].lower()
        for l in lots:
            if amt == 0:
                break
            if l["left"] == 0 or l["block"] > b or ts - l["ts"] > WINDOW:
                continue
            take = min(l["left"], amt)
            l["left"] -= take
            amt -= take
            cat, detail = classify(r["hash"], wallet, token, dest)
            if cat == "W" and hop == 1:
                children[dest].append(
                    {"root": l["root"], "amount": take, "left": take, "block": b, "ts": ts, "via": r["hash"]}
                )
            else:
                final = "W" if cat == "W" else cat
                out.append((l["root"], final, take, r["hash"], hop, detail))
    for l in lots:
        if l["left"]:
            out.append((l["root"], "H" if hop == 1 else "W", l["left"], None, hop, "not moved in 30d"))
    if hop == 1:
        grouped = base_group_outflows(token, children) if CHAIN == "base" and children else None
        for dest, ls in children.items():
            run_wallet(dest, token, ls, 2, out, None if grouped is None else grouped.get(dest, []))


def main():
    pop = cached_json("population.json")
    allw = cached_json("withdrawals.json")
    groups = sys.argv[1:] or ["vesting"]
    pop = [x for x in pop if x["group"] in groups]
    in_pop = {(x["tx"], x["logIndex"]) for x in pop}
    pairs = collections.defaultdict(list)
    for x in allw:  # every withdrawal of the pair is a lot; only population lots are scored
        pairs[(x["to"], x["token"])].append(x)
    pairs = {k: v for k, v in pairs.items() if any((x["tx"], x["logIndex"]) in in_pop for x in v)}
    print(f"wallet-token pairs to trace: {len(pairs)}")
    results = cached_json("trace_results.json") or {}
    pre, by_token = {}, collections.defaultdict(dict)
    for (wallet, token), ws in pairs.items():
        if f"{wallet}:{token}" not in results:
            by_token[token][wallet] = ws
    for i, (wallet, token) in enumerate(sorted(pairs, key=lambda k: (k[1], k[0]))):
        ws = pairs[(wallet, token)]
        key = f"{wallet}:{token}"
        if key in results:
            continue
        if CHAIN == "base" and token not in pre:
            # Base: one set of grouped log queries per token, covering all of its recipients (up to 500 per query)
            pre = {token: base_group_outflows(token, by_token[token])}
            flush_rpc_cache()
        lots = [
            {"root": f"{x['tx']}:{x['logIndex']}", "amount": x["amount"], "left": x["amount"], "block": x["block"], "ts": x["ts"]}
            for x in ws
        ]
        out = []
        run_wallet(wallet, token, lots, 1, out, pre[token].get(wallet, []) if CHAIN == "base" else None)
        results[key] = out
        if i % 25 == 0:
            flush_rpc_cache()
            save_json("trace_results.json", results)
            print(f"  traced {i}/{len(pairs)}", flush=True)
    save_json("trace_results.json", results)
    print("done")


if __name__ == "__main__":
    main()
