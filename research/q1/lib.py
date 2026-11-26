"""Shared helpers for the Q1 study.

Chain is chosen with the environment variable Q1_CHAIN: "ethereum" (default) or "base".
  ethereum: Etherscan V2 (free plan) + the public Ethereum node.  Cache in cache/, results in results/.
  base:     raw JSON-RPC only (PublicNode archive node, personal token in .env). Cache in cache_base/, results in
            results_base/. Etherscan's and Blockscout's free plans don't cover Base (checked 2026-11-23).
"""

import atexit
import hashlib
import json
import os
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import requests

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
CHAIN = os.environ.get("Q1_CHAIN", "ethereum")
if CHAIN not in ("ethereum", "base"):
    raise SystemExit(f"Q1_CHAIN must be ethereum or base, not {CHAIN!r}")
CACHE = HERE / ("cache" if CHAIN == "ethereum" else "cache_base")
CACHE.mkdir(exist_ok=True)
RESULTS = HERE / ("results" if CHAIN == "ethereum" else "results_base")

API = "https://api.etherscan.io/v2/api"
CHAIN_ID = 1
MIN_INTERVAL = 0.36  # free plan: 3 calls/second


def _load_key(name: str) -> str:
    key = os.environ.get(name)
    if not key:
        for line in (ROOT / ".env").read_text().splitlines():
            if line.startswith(name + "="):
                key = line.split("=", 1)[1].strip()
    if not key:
        raise SystemExit(f"{name} missing (.env)")
    return key


_KEY = _load_key("ETHERSCAN_API_KEY") if CHAIN == "ethereum" else None
_last = [0.0]


def etherscan(params: dict, cache: bool = True):
    """Call Etherscan V2 for chain 1; returns `result`. Responses are cached on disk by request params."""
    if CHAIN != "ethereum":
        raise RuntimeError("etherscan() is Ethereum-only; Base uses raw JSON-RPC")
    p = {"chainid": CHAIN_ID, **params}
    h = hashlib.sha256(json.dumps(p, sort_keys=True).encode()).hexdigest()[:24]
    f = CACHE / f"es_{h}.json"
    if cache and f.exists():
        return json.loads(f.read_text())
    for attempt in range(6):
        wait = MIN_INTERVAL - (time.time() - _last[0])
        if wait > 0:
            time.sleep(wait)
        _last[0] = time.time()
        try:
            r = requests.get(API, params={**p, "apikey": _KEY}, timeout=60)
            j = r.json()
        except Exception as e:  # network / JSON error: retry
            time.sleep(2 + attempt * 2)
            continue
        res = j.get("result")
        msg = str(j.get("message", ""))
        if "rate limit" in str(res).lower() or "Max calls" in str(res):
            time.sleep(1.5 + attempt)
            continue
        EMPTY = ("No records found", "No transactions found")
        if j.get("status") == "0" and msg not in EMPTY and "jsonrpc" not in j:
            # genuine error (not "no results")
            if attempt < 5 and "timeout" in str(res).lower():
                time.sleep(3)
                continue
            raise RuntimeError(f"Etherscan error {msg}: {res} for {params}")
        if j.get("status") == "0" and msg in EMPTY:
            res = []
        if "error" in j:
            raise RuntimeError(f"RPC error {j['error']} for {params}")
        if cache:
            f.write_text(json.dumps(res))
        return res
    raise RuntimeError(f"Etherscan failed after retries: {params}")


def rpc(method: str, params_obj: dict):
    """Etherscan proxy module (eth_call, eth_getTransactionReceipt, ...)."""
    return etherscan({"module": "proxy", "action": method, **params_obj})


def cached_json(name: str):
    f = CACHE / name
    return json.loads(f.read_text()) if f.exists() else None


def save_json(name: str, obj):
    (CACHE / name).write_text(json.dumps(obj))


# ---------- public node (JSON-RPC batches) for eth_call / eth_getCode / receipts ----------
if CHAIN == "ethereum":
    PUBLIC_RPC = "https://ethereum-rpc.publicnode.com"
else:  # the token is part of the URL; it is never printed or written to the cache (keys are method + params)
    PUBLIC_RPC = "https://base-rpc.publicnode.com/" + _load_key("PUBLICNODE_TOKEN")
WORKERS = 12  # Base: the node runs a batch one item at a time and rejects batches of ~10 log queries, so send
#               single requests in parallel instead (measured 2026-11-23: 3-14 queries/s with 8-16 workers)
_rpc_cache_file = CACHE / "rpc_cache.json"
_rpc_cache = json.loads(_rpc_cache_file.read_text()) if _rpc_cache_file.exists() else {}
_rpc_dirty, _rpc_last_write = False, time.time()


def flush_rpc_cache():
    """Write the RPC cache if it changed. Written to a temp file first, so a crash can't leave it half-written."""
    global _rpc_dirty, _rpc_last_write
    if _rpc_dirty:
        tmp = _rpc_cache_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(_rpc_cache))
        os.replace(tmp, _rpc_cache_file)
        _rpc_dirty = False
    _rpc_last_write = time.time()


atexit.register(flush_rpc_cache)


def _mark_and_flush(min_gap: float = 0):
    global _rpc_dirty
    _rpc_dirty = True
    if time.time() - _rpc_last_write > min_gap:
        flush_rpc_cache()


def _rpc_key(method, params):
    return method + ":" + json.dumps(params, sort_keys=True)


REVERT = "__revert__"


_local = threading.local()
BASE_SINGLE = {"eth_getLogs", "eth_getTransactionReceipt", "trace_transaction"}


def _session():
    if not hasattr(_local, "s"):
        _local.s = requests.Session()  # keep-alive: a fresh TLS connection per request was ~1.3 s per call
    return _local.s


def _one(item):
    try:
        x = _session().post(PUBLIC_RPC, json=item, timeout=120).json()
        return x if isinstance(x, dict) else {"id": item["id"], "error": "bad response"}
    except Exception:  # network error: report as a per-item error, retried by the caller
        return {"id": item["id"], "error": "network"}


def _send(body):
    """One JSON-RPC batch, except on Base for log queries, receipts and traces, which go as parallel single requests:
    the Base node rejects batches of ~10 log queries, and answers receipts inside a batch with null (checked
    2026-11-23/24). Other calls (eth_call, eth_getCode) batch fine: 100 in 0.34 s."""
    if CHAIN == "ethereum" or all(x["method"] not in BASE_SINGLE for x in body):
        r = _session().post(PUBLIC_RPC, json=body, timeout=120).json()
        if isinstance(r, dict):  # whole-batch error (rate limit etc.)
            raise RuntimeError("batch error")
        return r
    with ThreadPoolExecutor(WORKERS) as ex:
        return list(ex.map(_one, body))


def rpc_batch(calls, chunk: int = 50, passes: int = 8):
    """calls = [(method, params_list)]; returns results. Transient per-item errors are retried (up to `passes`);
    genuine reverts return None and are cached as reverts. Raises if anything is still missing at the end."""
    out = [None] * len(calls)
    todo = []
    for i, (m, p) in enumerate(calls):
        k = _rpc_key(m, p)
        if k in _rpc_cache:
            v = _rpc_cache[k]
            out[i] = None if v == REVERT else v
        else:
            todo.append(i)
    fetched = bool(todo)
    for n in range(passes):
        if not todo:
            break
        retry = []
        size = max(5, chunk // (2**n))
        for s in range(0, len(todo), size):
            idx = todo[s : s + size]
            body = [{"jsonrpc": "2.0", "id": j, "method": calls[i][0], "params": calls[i][1]} for j, i in enumerate(idx)]
            try:
                r = _send(body)
            except Exception:
                retry += idx
                time.sleep(2 + 2 * n)
                continue
            by_id = {x.get("id"): x for x in r}
            for j, i in enumerate(idx):
                x = by_id.get(j, {})
                if "result" in x and x["result"] is not None:
                    out[i] = x["result"]
                    _rpc_cache[_rpc_key(*calls[i])] = x["result"]
                elif "error" in x and ("revert" in str(x["error"]).lower() or (isinstance(x["error"], dict) and str(x["error"].get("message", "")).startswith("out of gas"))):
                    # out of gas only happens on our gas-capped calls: a definite "no", like a revert
                    out[i] = None
                    _rpc_cache[_rpc_key(*calls[i])] = REVERT
                elif "error" in x and "exceed maximum block range" in str(x["error"]):
                    raise RuntimeError(f"log query wider than the node allows: {calls[i]}")  # a bug, not transient
                elif "result" in x and x["result"] is None and calls[i][0] == "eth_getTransactionReceipt":
                    retry.append(i)  # receipt not served this time
                else:
                    retry.append(i)
            time.sleep(0.2 if CHAIN == "ethereum" else 0)
            if time.time() - _rpc_last_write > 300:  # long calls: save progress every 5 minutes
                _mark_and_flush()
        todo = retry
        if todo:
            time.sleep(3 + 3 * n)
    if fetched:
        _mark_and_flush(60)
    if todo:
        raise RuntimeError(f"public RPC: {len(todo)} calls still failing after {passes} passes, e.g. {calls[todo[0]]}")
    return out


# ---------- Base helpers ----------
BASE_GENESIS_TS = 1686789347  # Base block 0
# Base blocks were exactly 2 s apart up to block 53,556,127 (2026-11-05 18:00:01 UTC) and exactly 0.2 s apart after
# (five blocks per second). Checked against real block timestamps on 2026-11-25: 59 blocks around the switch and up to
# block 62M, no mismatch. Before that, 2 s was checked at blocks 0, 1, 16.8M and 50.3M.
BASE_SWITCH_BLOCK = 53_556_127
BASE_SWITCH_TS = BASE_GENESIS_TS + 2 * BASE_SWITCH_BLOCK
LOG_STEP = 50_000  # the node's maximum block range for eth_getLogs
# Data cut-off for Base follow-ups: no query goes past this block (2026-11-25 ~13:26 UTC, just below the chain head when
# the timestamp fix was re-run; it ends a 50,000-block slice). Second-hop windows that would end later are cut here.
BASE_DATA_END = 62_149_999


def block_ts(block: int) -> int:
    assert CHAIN == "base"
    if block <= BASE_SWITCH_BLOCK:
        return BASE_GENESIS_TS + 2 * block
    return BASE_SWITCH_TS + (block - BASE_SWITCH_BLOCK) // 5


def last_block_at(ts: int) -> int:
    """Base: the last block whose timestamp is <= ts."""
    assert CHAIN == "base"
    if ts <= BASE_SWITCH_TS:
        return (ts - BASE_GENESIS_TS) // 2
    return BASE_SWITCH_BLOCK + (ts - BASE_SWITCH_TS) * 5 + 4


def get_logs(address, topics, lo: int, hi: int):
    """All logs in [lo, hi] matching address (str or list) and topics. Queried in fixed 50,000-block slices on a
    fixed grid (so overlapping requests hit the cache), then trimmed to [lo, hi]."""
    start = lo - lo % LOG_STEP
    calls = [
        ("eth_getLogs", [{"address": address, "topics": topics, "fromBlock": hex(a), "toBlock": hex(a + LOG_STEP - 1)}])
        for a in range(start, hi + 1, LOG_STEP)
    ]
    out = []
    for res in rpc_batch(calls):
        out += [l for l in res if lo <= int(l["blockNumber"], 16) <= hi]
    return out
