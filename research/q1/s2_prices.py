"""Step 2: daily USD price for every withdrawn token (DefiLlama coins API, free, no key), then value each withdrawal.

Value = amount / 10**decimals * (DefiLlama daily price nearest to, and not more than 2 days from, the withdrawal time).
Tokens DefiLlama can't price are kept in the data but excluded from USD-weighted results (reported as a count).
"""

import json
import time

import requests

from lib import CHAIN, cached_json, save_json

START = 1735689600 - 86400 * 2  # a little before 2025-01-01
SPAN = 400  # daily points per request (API max 500); two requests cover to after 2026-10-21


def chart(token: str):
    key = f"llama_{token}.json"
    hit = cached_json(key)
    if hit is not None:
        return hit
    coin = {}
    for start in (START, START + SPAN * 86400):
        url = f"https://coins.llama.fi/chart/{CHAIN}:{token}?start={start}&span={SPAN}&period=1d"
        for attempt in range(5):
            try:
                j = requests.get(url, timeout=60).json()
                break
            except Exception:
                time.sleep(2 + 2 * attempt)
        else:
            raise RuntimeError(url)
        if "message" in j and "coins" not in j:
            raise RuntimeError(f"DefiLlama: {j['message']} ({url})")
        c = j.get("coins", {}).get(f"{CHAIN}:{token}")
        if c:
            prices = coin.get("prices", []) + c.get("prices", [])
            coin = {**c, "prices": prices}
        time.sleep(0.25)
    save_json(key, coin)
    return coin


def main():
    w = cached_json("withdrawals.json")
    tokens = sorted({x["token"] for x in w})
    meta = {}
    for i, t in enumerate(tokens):
        c = chart(t)
        meta[t] = {
            "symbol": c.get("symbol"),
            "decimals": c.get("decimals"),
            "prices": [(p["timestamp"], p["price"]) for p in c.get("prices", [])],
        }
        if i % 50 == 0:
            print(f"priced {i}/{len(tokens)}")
    unpriced = 0
    for x in w:
        m = meta[x["token"]]
        x["symbol"] = m["symbol"]
        x["usd"] = None
        if m["decimals"] is None or not m["prices"]:
            unpriced += 1
            continue
        ts, px = min(m["prices"], key=lambda p: abs(p[0] - x["ts"]))
        if abs(ts - x["ts"]) <= 2 * 86400:
            x["usd"] = x["amount"] / 10 ** m["decimals"] * px
        else:
            unpriced += 1
    save_json("withdrawals_priced.json", w)
    save_json("token_meta.json", {t: {k: v for k, v in m.items() if k != "prices"} for t, m in meta.items()})
    priced = [x for x in w if x["usd"] is not None]
    print(f"withdrawals: {len(w)}  priced: {len(priced)}  unpriced: {unpriced}")
    print(f"tokens priced: {sum(1 for m in meta.values() if m['prices'])}/{len(meta)}")
    print(f"total USD withdrawn (priced): ${sum(x['usd'] for x in priced):,.0f}")


if __name__ == "__main__":
    main()
