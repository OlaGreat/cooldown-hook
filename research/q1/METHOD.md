# Q1: Where do tokens unlocked from vesting streams go?

**Question.** When people withdraw unlocked tokens from vesting streams, how much of it is sold through Uniswap, compared with other on-chain venues, exchanges, market makers, or simply held?

**Why it matters.** Cooldown only helps if insider selling reaches Uniswap pools. If almost none does, the pitch moves to a market where it does (see `docs/COOLDOWN.md`, Q1).

**Status of this file.** These rules were written on 2026-11-20, **before** any destination results were computed. Any later change will be listed under "Changes" at the bottom, with its reason.

## Data sources

| What | Source | Checked how |
|---|---|---|
| Withdrawals | `WithdrawFromLockupStream` events from all 10 Sablier Lockup contracts on Ethereum (v1.0 to v4.0) | Addresses from docs.sablier.com deployment pages. The event signature was read in Sablier's source at each release tag: v1.0 has no token field, so the token is read with `getAsset(streamId)` |
| Stream details | `getStartTime`, `getEndTime` and `getSender` on the same contracts | Present in the source of every version |
| Token transfers and receipts | Etherscan V2 API (chain 1), free plan | Raw chain data |
| Prices | DefiLlama coins API, daily price (must be within 2 days of the withdrawal) | Tokens without a price are excluded from USD totals; the count is reported |
| Uniswap contracts | v2 factory `0x5C69bEe701ef814a2B6a3EDD4B1652CB9cc5aA6f`, v3 factory `0x1F98431c8aD98523631AE4a59f267346ea31F984`, v4 PoolManager `0x000000000004444c5dc75cB358380D2e3dE08A90` | developers.uniswap.org deployment pages |
| Exchange and market-maker labels | [eth-labels](https://github.com/dawsbot/eth-labels) `db.sqlite3` (Etherscan name tags, Ethereum rows last updated 2026-03-06) | Matched on the **name tag** using the fixed lists below. The category field is unreliable (e.g. "Binance Dep" rows are filed under `bilaxy`) |

**Window.** Withdrawals from 2025-01-01 00:00 UTC (block 21,525,891) to 2026-10-21 00:00 UTC (block 26,237,242). Each withdrawal is followed for **30 days**.

## Who counts (filters, applied in this order, with counts reported)

1. **No price:** DefiLlama can't price the withdrawal. Excluded from USD results.
2. **Not a project token:** stablecoins, plus ETH and BTC wrappers. This means the fixed symbol list below, or any token whose price stayed between $0.97 and $1.03 on at least 95% of priced days. These are payroll and payments, not unlocks.
   - Symbol list: USDC, USDT, DAI, USDS, USDe, FRAX, PYUSD, GHO, crvUSD, LUSD, RLUSD, USD0, FDUSD, TUSD, USDP, EURC, WETH, ETH, stETH, wstETH, WBTC, cbBTC, tBTC.
3. **Not vesting:** stream duration (end − start) under **180 days**.
4. **Too small:** withdrawal worth under **$1,000**.
5. **Group label, not an exclusion:** if one sender's streams of one token were withdrawn by more than **100** distinct recipients, they're labelled **mass distribution** (airdrop-like). All others are labelled **vesting-like**. The headline uses vesting-like; both groups are reported.

## Following the tokens

For each recipient wallet R and token T:
- Each withdrawal adds a **lot** (amount, time).
- Each later outflow of T from R, in block order, draws from the **oldest lot still inside its 30-day window**. Lots older than 30 days are counted as **held 30 days or more**.
- Tokens R already held before the withdrawal are ignored, so outflows are attributed to withdrawn tokens first. This is stated as a limitation.

Each outflow transaction is put into the **first** matching category:

| Code | Category | Rule |
|---|---|---|
| U | **Uniswap swap** | In the same transaction, T moves into a Uniswap v2 pair or v3 pool **and that pool emits a `Swap` event**, or T moves into the v4 PoolManager and it emits a v4 `Swap`. The pool must be confirmed by the official factory itself (`getPair` / `getPool` returns that address), so a contract only *claiming* `factory()` doesn't count. Aggregators and CoW batches that route through Uniswap count here |
| D | **Other on-chain sale** | Not U, but in the same transaction R receives **ETH** (an internal transfer, checked when WETH is unwrapped in the transaction) or a **cash-like asset**: WETH, USDC, USDT, DAI, USDS, USDe, WBTC, cbBTC, FRAX, PYUSD, GHO, crvUSD, stETH, wstETH, RLUSD |
| X | **Sent to exchange** | The destination's name tag matches an exchange in the list below |
| M | **Sent to market maker / OTC** | The destination's name tag matches a market maker in the list below |
| B | **Bridged or burned** | The destination is `0x0` (burn, including burn-and-mint bridges) or has a name tag containing "bridge" or "gateway". The tokens may be sold on another chain, which this study can't see |
| C | **Into a contract** | The destination is a contract that isn't U, D, X, M or B, and isn't a wallet-like contract (staking, lending, vaults, other) |
| W | **To an unlabelled wallet** | The destination has no label and is a wallet: no code, a **Safe multisig** (answers `getThreshold()`), or an **EIP-7702** delegated account (code starts `0xef0100`). Followed **one more step** (below) |
| H | **Held 30 days or more** | The lot was not moved within its 30-day window |

**Second step (W only).** The receiving wallet's outflows of T in the next 30 days are classified with the same rules U, D, X, M and C, drawing first-in-first-out up to the amount it received. If that wallet sends to an exchange-tagged address, which is the usual deposit-address pattern, it counts as X. Whatever isn't moved stays **W: unlabelled wallet, fate unknown**. There is no third step.

**Exchange list** (case-insensitive match on the name tag's first word or words): Binance, Coinbase, OKX, OKEx, Bybit, Kraken, Bitget, Gate, Gate.io, KuCoin, HTX, Huobi, MEXC, Crypto.com, Bitfinex, Upbit, Bithumb, Gemini, Bitstamp, Deribit, Bitvavo, Bitpanda, Poloniex, BingX, LBank, WhiteBIT, CoinEx, Korbit, Coinone, Robinhood, BitMart, Phemex, XT.com, Hotbit, AscendEX, Bitkub, Indodax, WazirX. FalconX is in the market-maker list, not here.

**Market-maker / OTC list:** Wintermute, Jump, GSR, Amber, Cumberland, DWF, Flowdesk, B2C2, FalconX, Galaxy Digital, Selini, Auros, Keyrock, Kronos, QCP, Alameda (historic), Wintermute OTC, Presto, Gravity Team, Laser Digital, Abraxas.

## Reported numbers (fixed in advance)

All shares are of **withdrawn USD value**, vesting-like group, within 30 days and at most 2 steps:
1. **Uniswap share:** U as a percentage of all withdrawn value.
2. **On-chain sold:** U + D, and Uniswap's slice of on-chain selling, U / (U + D).
3. **Exchanges and market makers:** X + M.
4. **Unknown:** W unknown + C, **bridged or burned:** B, and **held:** H.

Plus counts, top tokens, and transaction IDs for every classified outflow (`results/`).

**Decision rule, set before looking:**
- **GO:** U is **≥ 10%** of withdrawn value.
- **GREY:** 3–10%. Keep Ethereum, but also run the same study on Base.
- **NO-GO:** under 3%. Reposition to Base / DeFi-native tokens and repeat there.

## Base run (written 2026-11-23, before any Base results were computed)

Ethereum landed in GREY (5.7%), so, as the decision rule says, the same study is repeated on Base. **The rules, window, filters, categories, lists and thresholds are identical.** Only the data sources change:

| What | Base source | Checked how |
|---|---|---|
| Withdrawals | Same event, all 10 Sablier Lockup contracts on Base (v1.0 to v4.0), blocks 24,450,127 to 52,875,726 (same dates) | Addresses from docs.sablier.com (Base). On-chain, each answers `name()` with Sablier's NFT name and has streams |
| Token transfers, receipts, contract checks | Raw JSON-RPC from a PublicNode archive node (personal token). Transfers are read as `Transfer` logs, only inside each withdrawal's 30-day window | Etherscan's and Blockscout's free plans don't cover Base. Same chain data, read directly |
| ETH received (rule D) | The transaction's trace (`trace_transaction`): calls with value to the wallet | The same thing Etherscan lists as internal transactions |
| Timestamps | Block time is exactly 2 s: time = 1686789347 + 2 × block | Checked at blocks 0, 1, 16.8M and 50.3M |
| Prices | DefiLlama, `base:` prefix | Same API |
| Uniswap | v2 factory `0x8909Dc15e40173Ff4699343b6eB8132c65e18eC6`, v3 factory `0x33128a8fC17869897dcE68Ed026d694621f6FDfD`, v4 PoolManager `0x498581ff718922c3f8e6a244956af099b2652b2b` | Uniswap docs (Base). On-chain: the factories return the WETH/USDC pool and the pool points back; PoolManager emits v4 Swap |
| Cash-like (rule D) | WETH, USDC, USDbC, USDT, DAI, cbBTC, cbETH | Uniswap's default token list (version 22.34.0), Base entries |
| Labels | Same pinned eth-labels file, Base rows (11,271 tags, last updated 2026-03-06) | |
| Not a project token | The same symbol list plus USDbC and cbETH (Base only) | |

**Base-specific limits.**
- Aerodrome, Base's largest DEX, isn't Uniswap, so sales there count as D (other on-chain sale). That makes "Uniswap's slice of on-chain selling" on Base a direct Uniswap-versus-Aerodrome comparison.
- Exchange labels on Base are thinner than on Ethereum (11k tags against 113k), so more exchange deposits may show up as W.
- The "into a contract" table shows labels instead of verified contract names, because there is no free Base source-code API.

**Reading the Base result (set now).** The same thresholds apply. If Base reaches GO (≥ 10%) the pitch leads with Base; otherwise it leads with the on-chain-selling share. The Ethereum and Base results are both reported regardless of the outcome.

## Known limits (stated up front)
- Off-chain selling (OTC trades, hedging with perps, sales inside an exchange after a deposit) can't be seen. X and M mean "sent to", **not** "sold".
- Sablier mostly serves small and mid-size projects. Large projects (ENA, ARB) often use custom vesting or custodians, so they aren't in this sample.
- Labels come from Etherscan via eth-labels, last refreshed in March 2026. Unlabelled exchange deposit addresses are caught only by the second step.
- Tokens already in the wallet are ignored, and draws are first-in-first-out. This can over-attribute outflows to withdrawn tokens.

## Changes
- **2026-11-20, before any destination results were computed:**
  - U now also requires a `Swap` event and confirmation by the factory. **Reason:** adding liquidity also moves tokens into a pool, and that isn't a sale; and `factory()` can be faked.
  - D now requires ETH or a cash-like asset instead of "any other asset". **Reason:** staking and LP deposits return receipt tokens, and those aren't sales. Such transfers now fall under C.
  - The labels file is pinned to eth-labels commit `3446e22d`.
  - **2026-11-20, after a test run on the 4 largest wallets and before the full run:**
    - Added B (bridged or burned) and treat Safe multisigs and EIP-7702 accounts as wallets. **Reason:** in the test, RYZE was bridged to Arbitrum (a burn on Ethereum logged with chain ID 42161), and GEMS moved between two Safe multisigs. Both had been counted as C, which would have been misleading.
  - Name tags that start with an exchange or market-maker name but aren't its wallets are excluded from X and M. These are tags containing exploit, hack, attacker, phish, scam, dex, router, deployer, token, nft, mining pool, commerce, aggregator, bridge or contract. **Reason:** a check of the matches found "Bybit Exploiter …", "WazirX Exploiter …" and "OKX: DEX Router …" being counted as exchanges.
- **2026-11-21, after the full results were computed (logged because it changes the headline):**
  - U and D now require that **the wallet's own tokens** reach the venue. Either the wallet sends T straight to the Uniswap pool (or PoolManager), or it sends T to a contract that is not a wallet (a router, aggregator or CoW settlement), and T is then followed onward through such contracts (at most 4 transfers) until it reaches the pool. For D, the wallet must have sent T to such a contract, not to a wallet. **Reason:** a hand check of the largest U transactions found PAPPLE `0x4415a493…982a`. There, the wallet sent its tokens to a Safe, while in the same transaction the token contract sold its own collected fees on Uniswap. The old rule ("T enters a Uniswap pool somewhere in the transaction") counted that as the wallet selling on Uniswap. The fix can only lower U. D can move either way, because transfers that no longer count as U are checked against D next. The previous output is kept as `results/summary_v1.md` for comparison.
- **2026-11-24, Base run, before any Base destination results were computed:**
  - Filter 2 also excludes **AMM liquidity tokens**: tokens that answer both `token0()` and `token1()` on-chain (Uniswap v2 / Aerodrome pool shares). **Reason:** the Base population contained vested LP tokens (WETH/Fren Pet UNI-V2, vAMM-GAI/WETH, vAMM-WETH/KTA). These are pool receipts, not project tokens. The rule applies to both chains. On Ethereum it excludes nothing, and the Ethereum population is unchanged (checked).
- **2026-11-24, Base data access (no rule change):** the Base node limits a log query to 50,000 blocks and **20,000 results**. A query over either limit returns an error, never a cut-down result, and the scripts stop on any query that still fails after retries. So no Base result is built on a partial query. `results_base/summary_prelim_97pct.md` is a snapshot taken when 97.3% of value had been traced. The final `results_base/summary.md` covers 100%, and its headline matches the snapshot (1.9%).
- **2026-11-25, Base, after the Base results were computed (a measurement error, logged because it can change the result):**
  - Base's block time changed from 2 s to 0.2 s at block 53,556,128 (2026-11-05 18:00:01 UTC). This was found while building the Sablier fork test, and checked against the real timestamps of 59 blocks (no mismatch). The trace had converted blocks to times with the 2 s rule throughout, so it had two errors. Follow-up windows were cut short: 30 × 43,200 blocks cover only about 17 days after the switch. And transfers after the switch got timestamps that were too late, so some of them fell outside the 30-day window.
  - Fix: `lib.block_ts` and `lib.last_block_at` now use the two block times, and each lot's follow-up ends at the last block within 30 days of its timestamp (`s4_trace.window_end`). Ethereum is unchanged.
  - Re-traced: every wallet-token pair whose two-hop follow-up (up to 60 days) could reach past the switch, which is 412 of 953 pairs. The rest end before the switch, where both rules agree. The previous output is kept as `results_base/summary_blocktime_v1.md`.
  - Data cut-off: no Base query goes past block 62,149,999 (2026-11-25, about 13:26 UTC). With correct 30-day windows, some second-hop windows (which start at a transfer up to about 2026-11-19) would end in December, after the re-run date. Those windows are cut at the cut-off, so a few second-hop follow-ups are shorter than 30 days; all first-hop windows end before it.
  - Effect, bounded before the re-run: 7.2% of vesting value and 62.8% of mass-group value had follow-ups under 30 days. Longer windows mainly move value out of "held" (H) into the other categories. Because transfers are matched to withdrawals first-in, first-out, a corrected timestamp can also move a transfer from one withdrawal to another, so small shifts between other categories are possible too. The worst case (all affected held value sold on Uniswap) was 5.6% for the vesting group.
  - Result of the re-run: longer windows found 14 more outflows worth $83k. They are mostly VVV going into staking (C), $8k to an unlabelled wallet (W), and about $1k sold on Uniswap (U). The vesting group's Uniswap share stays 1.9% and held (H) goes from 11.2% to 11.1%. The equal-weight Uniswap share goes from 12.6% to 12.8%, and the mass group is unchanged. The Base reading (NO-GO) stands.
