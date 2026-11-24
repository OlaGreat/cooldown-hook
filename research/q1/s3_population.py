"""Step 3: apply the METHOD.md filters (in order) and label vesting-like vs mass distribution.

Stream start/end/sender are read on-chain (getStartTime / getEndTime / getSender, present in every Sablier version).
"""

import collections

from lib import CHAIN, cached_json, rpc_batch, save_json

STABLE_OR_WRAPPER = {
    s.lower()
    for s in "USDC USDT DAI USDS USDe FRAX PYUSD GHO crvUSD LUSD RLUSD USD0 FDUSD TUSD USDP EURC WETH ETH stETH wstETH WBTC cbBTC tBTC".split()
    # Base-only counterparts (Uniswap default token list, Base): bridged USDC, and Coinbase's staked ETH (like stETH)
    + ("USDbC cbETH".split() if CHAIN == "base" else [])
}
SEL = {"start": "0xbc2be1be", "end": "0x9067b677", "sender": "0xb971302a"}
MIN_DURATION = 180 * 86400
MIN_USD = 1000
MASS_RECIPIENTS = 100


def is_stable_by_price(token, metas):
    prices = [p["price"] for p in cached_json(f"llama_{token}.json").get("prices", [])]
    if not prices:
        return False
    band = sum(1 for p in prices if 0.97 <= p <= 1.03)
    return band / len(prices) >= 0.95


def main():
    w = cached_json("withdrawals_priced.json")
    meta = cached_json("token_meta.json")
    funnel = [("all withdrawals", len(w), None)]

    w1 = [x for x in w if x["usd"] is not None]
    funnel.append(("1. priced by DefiLlama", len(w1), sum(x["usd"] for x in w1)))

    stable = {t for t, m in meta.items() if (m["symbol"] or "").lower() in STABLE_OR_WRAPPER or is_stable_by_price(t, meta)}
    # AMM liquidity tokens (Uniswap v2 / Aerodrome pool shares) answer token0() and token1(); they aren't project tokens
    cand = sorted({x["token"] for x in w1} - stable)
    r = rpc_batch([("eth_call", [{"to": t, "data": s}, "latest"]) for t in cand for s in ("0x0dfe1681", "0xd21220a7")])
    lp = {t for i, t in enumerate(cand) if all(v and len(v) == 66 and int(v, 16) for v in r[2 * i : 2 * i + 2])}
    print(f"LP tokens excluded: {len(lp)}", sorted(meta[t]["symbol"] or t for t in lp))
    w2 = [x for x in w1 if x["token"] not in stable | lp]
    funnel.append(("2. project tokens only (no stables/ETH/BTC/LP)", len(w2), sum(x["usd"] for x in w2)))

    # stream details for the remaining streams
    streams = sorted({(x["contract"], x["streamId"]) for x in w2})
    calls = []
    for c, sid in streams:
        arg = format(sid, "064x")
        for k in ("start", "end", "sender"):
            calls.append(("eth_call", [{"to": c, "data": SEL[k] + arg}, "latest"]))
    res = rpc_batch(calls)
    info, failed = {}, 0
    for i, s in enumerate(streams):
        a, b, snd = res[3 * i : 3 * i + 3]
        if a is None or b is None or snd is None:
            failed += 1
            continue
        info[s] = {"start": int(a, 16), "end": int(b, 16), "sender": "0x" + snd[-40:]}
    print(f"streams: {len(streams)}  details read: {len(info)}  failed: {failed}")

    w3 = []
    for x in w2:
        s = info.get((x["contract"], x["streamId"]))
        if s is None:
            continue
        x.update(s)
        if s["end"] - s["start"] >= MIN_DURATION:
            w3.append(x)
    funnel.append(("3. vesting streams (>= 180 days)", len(w3), sum(x["usd"] for x in w3)))

    w4 = [x for x in w3 if x["usd"] >= MIN_USD]
    funnel.append(("4. withdrawals >= $1,000", len(w4), sum(x["usd"] for x in w4)))

    recips = collections.defaultdict(set)
    for x in w3:  # count recipients over all vesting withdrawals of that sender+token
        recips[(x["sender"], x["token"])].add(x["to"])
    for x in w4:
        x["group"] = "mass" if len(recips[(x["sender"], x["token"])]) > MASS_RECIPIENTS else "vesting"

    save_json("population.json", w4)
    print("\nFUNNEL")
    for name, n, usd in funnel:
        print(f"  {name:48s} {n:>7,}" + (f"   ${usd:,.0f}" if usd is not None else ""))
    for g in ("vesting", "mass"):
        xs = [x for x in w4 if x["group"] == g]
        print(
            f"  group {g:8s}: withdrawals {len(xs):,}  USD ${sum(x['usd'] for x in xs):,.0f}  "
            f"tokens {len({x['token'] for x in xs})}  recipients {len({x['to'] for x in xs})}"
        )
    print("\nTOP TOKENS (vesting-like, by USD)")
    by = collections.defaultdict(float)
    for x in w4:
        if x["group"] == "vesting":
            by[(x["symbol"], x["token"])] += x["usd"]
    for (sym, t), usd in sorted(by.items(), key=lambda kv: -kv[1])[:15]:
        print(f"  {sym or '?':10s} {t}  ${usd:,.0f}")


if __name__ == "__main__":
    main()
