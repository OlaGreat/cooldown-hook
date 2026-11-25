# Cooldown: build plan, loopholes and solutions

*Insider unlocks that can't be dumped into the pool.* · Off-theme · Solo · Nov 19 – Dec 3, 2026

**Legend:** ✅ verified in code or docs · 🔧 our design decision · ❓ open, with the test that answers it

---

## 1. What we are building (one paragraph)

Team and investor tokens leaving vesting go into **Cooldown**, a Uniswap v4 hook and vault, instead of into insiders' wallets.

Each insider registers a **public sell plan**: total amount, maximum pace, minimum price, and payout address. The plan only activates after a **cooling-off period**, and any change restarts the clock.

When someone **buys** the token in the Cooldown pool, the hook fills part of that buy from insider inventory, and the rest goes through the AMM as normal. **Sells are never touched.** Insider fills are capped by the plan's pace, by a share of the pool's organic buy volume (like Rule 144), and per block.

Every plan, fill and balance is public.

---

## 2. Verified foundations ✅

| Building block | What we confirmed |
|---|---|
| **Partial fills** | v4-core `Hooks.beforeSwap`: with `BEFORE_SWAP_RETURNS_DELTA`, the hook's *specified* delta is added to `amountToSwap`, so the AMM only swaps the remainder. It reverts with `HookDeltaExceedsSwapAmount` if the hook takes more than the swap, and the swap type (exact-in or exact-out) can't flip. Any *unspecified* delta goes on to `afterSwap`. **Works for both exact-in and exact-out buys.** |
| Reference pattern | OpenZeppelin `BaseCustomCurve._beforeSwap` builds `toBeforeSwapDelta(specified, -unspecified)` for each swap direction. Copy the sign conventions, with credit. |
| Hooks only on new pools | A v4 pool's hook is fixed when the pool is created, so Cooldown means **a new TOKEN/quote v4 pool with the Cooldown hook** (see L1). |
| **Sablier** | `withdrawMax(streamId, to)` and `withdrawableAmountOf(streamId)`. Withdrawing to *any* address needs the recipient (the NFT owner) or an approved address; anyone can withdraw *to the recipient*. Withdrawals require `msg.value` ≥ `calculateMinFeeWei(streamId)`. `isCancelable` and `isTransferable` are readable. **`renounce(streamId)`**, sender only and irreversible, permanently removes the right to cancel. Deployed on Ethereum, Base, **Unichain**, Robinhood and more (v4.0, non-upgradeable). |
| Routing | Uniswap docs: "Uniswap Labs routing picks up many hooks automatically" and "some hooks have to be reviewed and allowlisted" through a form (see L1). |
| Prior art | **CoW Swap TWAP**: splits a big order into timed limit orders with a minimum price, run from a Safe. It's public only if dispatched, can be cancelled any time, and has **no cooling-off, no buy-only rule and no volume cap**. That's the gap Cooldown fills. Not yet checked: Hedgey, Streamflow (Solana). |
| Problem evidence | Keyrock: 90% of unlocks push the price down, team unlocks show the worst drops (−25%), and the decline starts about 30 days early. Tokenomist: $18.77B of insider unlocks in 2025. The Tie: 544 events exceeded a full day's volume. |
| Novelty | 0 of 759 past UHI projects deal with insider unlocks, Rule 144, 10b5-1 or cooling-off. |

---

## 3. Architecture 🔧

| Contract | Job |
|---|---|
| `CooldownHook` | Permissions: `beforeSwap` + `beforeSwapReturnDelta` (fills), `afterSwap` (volume and TWAP bookkeeping), `afterInitialize`. Keeps the **swap path O(1)**: one aggregate inventory, no loops over plans. |
| `PlanRegistry` | Plans, cooling-off, amendments, exit notices, minimum prices. An epoch rollover (off the swap path, callable by anyone) turns active plans into the next epoch's **fill budget**. |
| `InventoryVault` | Holds insider tokens. Credits proceeds to plans through a pro-rata accumulator (the "rewards-per-share" pattern), so the swap path never touches individual plans. |
| `SablierAdapter` | Accepts a stream NFT **only if `!isCancelable` and `isTransferable`**, then pulls vested tokens with `withdrawMax(id, vault)`, paying the min fee. A direct-beneficiary mode is also supported. |
| Oracle | A per-block TWAP accumulator in the hook. OpenZeppelin `BaseOracleHook` is an option. |

**Fill on a buy (TOKEN out):**
1. `budget = min(epochBudgetLeft, perBlockCapLeft, fillFraction × buyAmount)`
2. `price = max(spot × (1 + lpFee), TWAP × (1 + lpFee), highestActiveMinPrice)`
3. If the price makes the fill uneconomic for the buyer, skip it.
4. Return the specified delta, so the AMM swaps the rest.
5. Pay the LP-fee-equivalent on the filled part to in-range LPs with **`PoolManager.donate`** ❓ (verify the `donate` signature), so LPs aren't harmed by the fills.

---

## 4. Loopholes and solutions

| # | Loophole | Severity | Solution 🔧 | Test 🧪 |
|---|---|---|---|---|
| L1 | **No buyers reach the pool.** Liquidity sits in older v2/v3 pools, the hook is only on a new pool, and routing may need allowlisting. | High (real-world impact) | The team seeds the Cooldown pool, as teams often provide liquidity anyway. Fills are priced at the AMM's *best* (first-unit) price, which is **better than the AMM average for the whole order**, so routers should prefer it. Submit the hook to the **Uniswap allowlist form**. Optionally emit the URC-2 `HookSwap` event and a URC-4 quote for routers. State it openly. | Quote comparison: the same buy with vs without the hook shows price improvement |
| L2 | **Cancelable Sablier stream:** the team that created it cancels and takes back the unvested tokens. | High | Reject unless `isCancelable == false`. The team calls `renounce` first. | Depositing a cancelable stream reverts |
| L3 | **Insider just withdraws from Cooldown and dumps.** | High | No instant exit. Exit = **public exit notice + the same cooling-off**, then the tokens are released. The dashboard shows pending exits, so the market sees it coming. | Exiting before the cooling-off ends reverts |
| L4 | **Only part of the allocation is enrolled**; the rest gets dumped elsewhere. | Medium (can't prevent) | Each plan declares the insider's total allocation; the dashboard shows **"% of insider supply enrolled"** as the trust signal. Opt-in, stated openly. | — |
| L5 | **Price manipulation:** sell to push the spot price down, then buy insider tokens cheap. | High | Fill price uses **max(spot, TWAP)**, plus the minimum price and per-block caps. | Push the spot price down, then buy: the fill happens at TWAP or doesn't happen |
| L6 | **Stale pool price:** the token pumps on an exchange and arbitrageurs buy insider tokens at the lagging pool price. | Medium | Fill only a fraction (e.g. 30%) of each buy, per-block caps, minimum price, optional Chainlink floor if the token has a feed. The same exposure as any LP, stated. | Simulate an outside price jump; measure the insider's slippage vs selling via TWAP |
| L7 | **Wash buying to raise the volume cap.** | Medium | Cap = min(declared plan pace, x% of a **4-week time-weighted organic buy volume excluding hook fills**, supply cap). Wash volume pays real fees. | A flash-loan buy/sell in one block doesn't move the cap |
| L8 | **Several plans competing for fills.** | Low | An epoch budget per plan (pace-weighted), filled from aggregate inventory, with pro-rata proceeds through the accumulator | Two plans with different paces get a correct split |
| L9 | **LPs lose fee income** on the filled part. | Medium | Donate the LP-fee-equivalent to in-range LPs | LP fees with the hook ≥ without it, for the same buys |
| L10 | **Plan gaming:** amend right before a good moment. | Low | Any amendment restarts the cooling-off. Minimum price can only be raised without a restart. | Amend, then fill before the new start: reverts |
| L11 | **Insider hedges with perps or sells OTC.** | Can't prevent | Out of scope; stated openly. Tokens *inside* Cooldown can only leave through the plan. | — |
| L12 | **Weird tokens** (fee-on-transfer, rebasing). | Medium | Balance-delta checks on deposit; reject unsupported tokens | Fee-on-transfer token reverts |
| L13 | **Gas on the swap path.** | Medium | O(1) beforeSwap; per-plan work in the epoch rollover and claims | `forge test --gas-report`, target a small overhead per buy |
| L14 | **Legal framing.** | Low | Present as "inspired by Rule 144 / 10b5-1", **not** as legal compliance | README wording |
| L15 | **`donate` reverts when the pool has no liquidity at the current price** (`NoLiquidityToReceiveFees`, Pool.sol:468), which kills the whole buy. Found in the Nov 20 spike. | High | Check `getLiquidity(poolId) > 0` before donating. If it's zero, the LP share goes to the plan, or is held and donated later. | `test_DonateWithNoInRangeLiquidity_*` (spike, passing) |
| L16 | **Hook fills don't appear in the pool's `Swap` event**: it only records the AMM's share, and a 100% fill shows 0/0. Indexers and dashboards would miss Cooldown sales. | Medium | Emit OpenZeppelin's `HookSwap` event (IHookEvents) on every fill. This also helps L7, since `Swap` already gives organic volume only. | `test_FullFill_AMMUntouched` (spike, passing) |

**Open questions ❓**
- **Q1 ✅ ANSWERED Nov 24** (full study in `research/q1`, rules fixed in advance in `research/q1/METHOD.md`). It grew from the planned one-day sample into every Sablier vesting-stream withdrawal from 2025-01-01 to 2026-10-21, followed for 30 days:
  - **Ethereum** ($141.8M, 129 tokens): 5.7% of withdrawn value was swapped on Uniswap (GREY under the pre-set rule). Uniswap is **75% of all on-chain selling** of these tokens.
  - **Base** ($168.5M, 91 tokens): 1.9% on Uniswap (NO-GO); Uniswap is 32% of on-chain selling, and most of the rest is Aerodrome.
  - **Decision:** pitch and demo on Ethereum, framed on Uniswap's share of insider on-chain selling.
- **Q2:** does the router need allowlisting for return-delta hooks? Submit the form early and demo with direct swaps regardless.
- **Q3 ✅ ANSWERED Nov 20** (source read in v4-core d153b048, the copy pinned by OZ uniswap-hooks v1.3.0-rc.0, and proven by `test/spike/FillMechanics.t.sol`: 12 passing tests, and deliberately broken versions fail):
  - **Signs:** a positive hook delta means the hook is owed tokens. Exact-in buy: `toBeforeSwapDelta(+pay, -tokensOut)`. Exact-out buy: `toBeforeSwapDelta(-tokensOut, +pay)`. The same holds whether TOKEN is currency0 or currency1. The buyer's delta is the AMM's delta minus the hook's (Hooks.sol:307-312).
  - **Full fill:** the AMM is skipped (Pool.sol:320), so the price doesn't move and `Swap` shows 0/0. **Overfill** reverts with `HookDeltaExceedsSwapAmount`.
  - **`donate`** can be called from inside `beforeSwap` or `afterSwap`. Fee growth rises by exactly `amount·2^128/liquidity`, and the LP collects it (within 1 wei). It only reaches LPs in range at that moment, and it reverts with zero liquidity (see L15).
  - **Accounting:** the PoolManager rejects any unbalanced hook (`CurrencyNotSettled`), so sign bugs fail loudly.
  - **Router compatibility ✅:** the hook's `settle` calls `sync()` mid-swap. Uniswap's Universal Router (main: `Dispatcher` → `V4SwapRouter` → `PermissionedV4Router` → `V4Router`) pays through `DeltaResolver._settle`, which does sync → pay → settle as one step and never leaves a `sync` open across a swap. The code is identical in periphery 7ebd04b1 (our pin) and in current main. A custom router that syncs *before* swapping would break, so a hardening option is to hold inventory as ERC-6909 claims and settle by `burn`, with no `sync`.

---

## 5. Build plan (15 days left)

| Day | Date | Work | Output |
|---|---|---|---|
| 1 | **Nov 19** | Scaffold Foundry + v4-core/periphery + OZ uniswap-hooks; deploy a TOKEN/USDC pool with a stub hook in tests | Green CI |
| 2 | Nov 20 | **Q1 data test (time-boxed)** + verify Q3 (donate, delta signs) with spike tests | Go/no-go note |
| 3–4 | Nov 21–22 | `CooldownHook` partial fill: buy-only, fill fraction, price = max(spot, TWAP, minPrice), per-block cap, exact-in and exact-out | Core fill tests (L5) |
| 5 | **Nov 23** | `PlanRegistry`: plans, cooling-off, amendments, exit notice (L3, L10). **Progress update 1** (Lagos: Tue 8:59am) | Update sent |
| 6–7 | Nov 24–25 | Epoch budgets, volume tracker, caps (L7, L8), proceeds accumulator, LP donate (L9) | Fuzz + invariant tests |
| 8 | Nov 26 | `SablierAdapter` (L2) + direct beneficiary; reject odd tokens (L12) | Fork test on Base/Unichain Sablier |
| 9–10 | Nov 27–28 | Experiments: replay a real unlock through Cooldown vs a dump, the manipulation suite, a price-improvement quote (L1) | Results tables |
| 11 | **Nov 30** | Gas report (L13), self-audit (claim → test map). **Progress update 2** | Update sent |
| 12–13 | Dec 1–2 | Dashboard: plans, cooling-off timers, inventory, % enrolled, fills; README (credits, "No partner integrations" unless built, threat model) | Frontend + README |
| 14 | **Dec 3** | Video (own voice, ≤5 min), final checks, **submit before 11:59pm PT (Lagos: Fri Dec 4, 8:59am)** | Submitted |

**Cut order if behind:** URC-2/4 router support → Chainlink floor → dashboard polish → direct-beneficiary mode.
**Never cut:** buy-only fills with the TWAP floor, cooling-off, the exit notice, the non-cancelable Sablier check, caps, tests.

---

## 6. Demo story (≤5 min)
1. The problem: Keyrock numbers, plus one real unlock chart.
2. The idea: Rule 144 + 10b5-1 inside the pool.
3. Live: register a plan, wait out the cooling-off (time-warp), then buys get partially filled and sells are untouched.
4. Attacks fail: manipulation buys at TWAP, cancelable stream rejected, instant exit reverts.
5. Replay: a real unlock with vs without Cooldown, comparing the price path and the insider's average sale price.
