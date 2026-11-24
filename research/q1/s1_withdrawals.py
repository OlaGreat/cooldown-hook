"""Step 1: every Sablier Lockup withdrawal in the study window (Ethereum, or Base with Q1_CHAIN=base).

Event, checked in Sablier's source at each release tag (see METHOD.md):
  v1.1+ : WithdrawFromLockupStream(uint256 indexed streamId, address indexed to, IERC20 indexed token, uint128 amount)
  v1.0  : WithdrawFromLockupStream(uint256 indexed streamId, address indexed to, uint128 amount)   (no token: read via getAsset)
"""

from lib import CHAIN, block_ts, etherscan, get_logs, rpc, rpc_batch, save_json

TOPIC0 = "0x40b88e5c41c5a97ffb7b6ef88a0a2d505aa0c634cf8a0275cb236ea7dd87ed4d"
TOPIC0_V10 = "0xfa54f9f9bdcdd28778cbb9f78490df6691cc4e2729588e10f4cc0a26c465686a"
GET_ASSET = "0xeac8f5b8"  # getAsset(uint256), v1.x
FROM_BLOCK = 21525891  # 2025-01-01 00:00 UTC
TO_BLOCK = 26237242  # 2026-10-21 00:00 UTC (30 days before the Nov 20 2026 run)

# Source: docs.sablier.com deployment pages (Ethereum Mainnet), fetched 2026-11-20.
CONTRACTS = {
    "0xB10daee1FCF62243aE27776D7a92D39dC8740f95": "v1.0 LockupLinear",
    "0x39EFdC3dbB57B2388CcC4bb40aC4CB1226Bc9E44": "v1.0 LockupDynamic",
    "0xAFb979d9afAd1aD27C5eFf4E27226E3AB9e5dCC9": "v1.1 LockupLinear",
    "0x7CC7e125d83A581ff438608490Cc0f7bDff79127": "v1.1 LockupDynamic",
    "0x3962f6585946823440d274aD7C719B02b49DE51E": "v1.2 LockupLinear",
    "0x9DeaBf7815b42Bf4E9a03EEc35a486fF74ee7459": "v1.2 LockupDynamic",
    "0xf86B359035208e4529686A1825F2D5BeE38c28A8": "v1.2 LockupTranched",
    "0x7C01AA3783577E15fD7e272443D44B92d5b21056": "v2.0 Lockup",
    "0xcF8ce57fa442ba50aCbC57147a62aD03873FfA73": "v3.0 Lockup",
    "0x93b37Bd5B6b278373217333Ac30D7E74c85fBDCB": "v4.0 Lockup",
}

# Base: same window. Block = first block at or after the timestamp (Base time = 1686789347 + 2 * block).
BASE_FROM_BLOCK = 24450127  # 2025-01-01 00:00:01 UTC
BASE_TO_BLOCK = 52875726  # 2026-10-20 23:59:59 UTC
# Source: docs.sablier.com deployment pages (Base), fetched 2026-11-23. Checked on-chain the same day: each answers
# name() with Sablier's NFT name ("Sablier V2 Lockup Linear NFT", ..., "Sablier Lockup NFT") and has streams.
BASE_CONTRACTS = {
    "0x6b9a46C8377f21517E65fa3899b3A9Fab19D17f5": "v1.0 LockupLinear",
    "0x645B00960Dc352e699F89a81Fc845C0C645231cf": "v1.0 LockupDynamic",
    "0xFCF737582d167c7D20A336532eb8BCcA8CF8e350": "v1.1 LockupLinear",
    "0x461E13056a3a3265CEF4c593F01b2e960755dE91": "v1.1 LockupDynamic",
    "0x4CB16D4153123A74Bc724d161050959754f378D8": "v1.2 LockupLinear",
    "0xF9E9eD67DD2Fab3b3ca024A2d66Fcf0764d36742": "v1.2 LockupDynamic",
    "0xf4937657Ed8B3f3cB379Eed47b8818eE947BEb1e": "v1.2 LockupTranched",
    "0xb5D78DD3276325f5FAF3106Cc4Acc56E28e0Fe3B": "v2.0 Lockup",
    "0xe261b366f231b12fcb58d6bbd71e57faee82431d": "v3.0 Lockup",
    "0xc19a09A66887017F603E5dF420ed3Cb9a5c07C0A": "v4.0 Lockup",
}


def base_rows():
    """Base: one log query per 50,000 blocks covering all 10 contracts and both event versions."""
    ver = {a.lower(): v for a, v in BASE_CONTRACTS.items()}
    raw = get_logs(list(BASE_CONTRACTS), [[TOPIC0, TOPIC0_V10]], BASE_FROM_BLOCK, BASE_TO_BLOCK)
    rows = []
    for r in raw:
        v = ver[r["address"].lower()]
        # the event must match the contract's version (v1.0 has no token topic)
        if (r["topics"][0] == TOPIC0_V10) != v.startswith("v1.0"):
            raise RuntimeError(f"unexpected event version in {r['transactionHash']}")
        rows.append((r["address"], v, r))
    v10 = [(a, int(r["topics"][1], 16)) for a, v, r in rows if v.startswith("v1.0")]
    assets = dict(zip(v10, rpc_batch([("eth_call", [{"to": a, "data": GET_ASSET + format(s, "064x")}, "latest"]) for a, s in v10])))
    out = []
    for a, v, r in rows:
        sid = int(r["topics"][1], 16)
        token = "0x" + assets[(a, sid)][-40:] if v.startswith("v1.0") else "0x" + r["topics"][3][-40:]
        blk = int(r["blockNumber"], 16)
        out.append(
            {
                "contract": a.lower(),
                "version": v,
                "streamId": sid,
                "to": "0x" + r["topics"][2][-40:],
                "token": token.lower(),
                "amount": int(r["data"][2:66], 16),
                "block": blk,
                "ts": block_ts(blk),
                "tx": r["transactionHash"],
                "logIndex": int(r["logIndex"], 16),
            }
        )
    for v in sorted(set(ver.values())):
        print(f"{v:22s} withdrawals: {sum(1 for x in out if x['version'] == v)}")
    return out


def logs(address: str, lo: int, hi: int, topic0: str = TOPIC0) -> list:
    """All matching logs in [lo, hi]; splits the range when a page is full (1000-record cap)."""
    res = etherscan(
        {
            "module": "logs",
            "action": "getLogs",
            "address": address,
            "topic0": topic0,
            "fromBlock": lo,
            "toBlock": hi,
            "page": 1,
            "offset": 1000,
        }
    )
    if len(res) < 1000:
        return res
    mid = (lo + hi) // 2
    return logs(address, lo, mid, topic0) + logs(address, mid + 1, hi, topic0)


def main():
    out = base_rows() if CHAIN == "base" else []
    for addr, ver in CONTRACTS.items() if CHAIN == "ethereum" else ():
        v10 = ver.startswith("v1.0")
        rows = logs(addr, FROM_BLOCK, TO_BLOCK, TOPIC0_V10 if v10 else TOPIC0)
        print(f"{ver:22s} {addr}  withdrawals: {len(rows)}")
        for r in rows:
            if v10:
                sid = int(r["topics"][1], 16)
                tok = rpc("eth_call", {"to": addr, "data": GET_ASSET + format(sid, "064x"), "tag": "latest"})
                token, amount = "0x" + tok[-40:], int(r["data"][2:66], 16)
            else:
                token, amount = "0x" + r["topics"][3][-40:], int(r["data"][2:66], 16)
            out.append(
                {
                    "contract": addr.lower(),
                    "version": ver,
                    "streamId": int(r["topics"][1], 16),
                    "to": "0x" + r["topics"][2][-40:],
                    "token": token.lower(),
                    "amount": amount,
                    "block": int(r["blockNumber"], 16),
                    "ts": int(r["timeStamp"], 16),
                    "tx": r["transactionHash"],
                    "logIndex": int(r["logIndex"], 16) if r["logIndex"] != "0x" else 0,
                }
            )
    # de-duplicate (range splits can't overlap, but be safe)
    seen, uniq = set(), []
    for w in out:
        k = (w["tx"], w["logIndex"])
        if k not in seen:
            seen.add(k)
            uniq.append(w)
    save_json("withdrawals.json", uniq)
    print("total withdrawals:", len(uniq), " distinct tokens:", len({w["token"] for w in uniq}))


if __name__ == "__main__":
    main()
