# Cooldown

A Uniswap v4 hook that lets insider token unlocks (team, investor and treasury tokens) be sold **only into incoming buys**, under a public plan committed in advance. The idea borrows from the US Rule 144 volume limits and Rule 10b5-1 trading plans. It is inspired by them, not a way to comply with them.

Unlocked tokens can't be dumped into the pool. When someone buys, the hook fills part of the buy from insider inventory, at no less than the pool's own price and never below the recent average (TWAP). The rest of the buy goes through the AMM as normal. Sells are never touched.

Built for the UHI11 Uniswap Hookathon (Atrium).

> **Status: work in progress.** The fill engine (`CooldownHook`) and the plan rules (`PlanRegistry`), including per-epoch pace and volume caps, are built and tested. Still to come: the LP fee share, the Sablier adapter and a dashboard. Each defence below is marked as built or planned.

## Why

Insider unlocks are a known source of selling pressure. Before building, we measured where unlocked tokens actually go. We followed every withdrawal from Sablier vesting streams (Jan 2025 to Oct 2026) for 30 days ([`research/q1`](research/q1), rules fixed in advance in [`METHOD.md`](research/q1/METHOD.md)):

| Vesting withdrawals | Ethereum | Base |
|---|---:|---:|
| Value followed | $141.8M (129 tokens) | $168.5M (91 tokens) |
| Swapped on Uniswap | 5.7% | 1.9% |
| **Uniswap's share of all on-chain selling** | **75%** | 32% |

On Ethereum, three-quarters of insider on-chain selling goes through Uniswap pools, and that's the flow Cooldown handles. Each scored transfer is listed with its transaction ID in `research/q1/results*/outflows.csv`.

## How it works

1. **Plan.** An insider the pool admin has approved (team, investors, treasury) deposits tokens in `PlanRegistry` with public terms: pace per day, minimum price, payout address, and their total allocation (so anyone can see what share is enrolled).
2. **Cooling-off.** The plan can only be activated after a fixed cooling-off period. Until then, none of its tokens are sold.
3. **Epochs.** Selling runs in epochs (one day by default). Once per epoch anyone can call `rollover`. It credits each plan's proceeds, takes back what didn't sell, and puts a new **tranche** on sale for each active plan. The tranche is at most one day of the plan's pace, and all of a pool's tranches together can be capped at a share of the average organic buy volume of the last 28 epochs. A plan asking more than the market price sits the epoch out.
4. **Fills.** On every buy, `CooldownHook` fills up to a set share (`fillBps`) from the tranches on sale, in `beforeSwap` with a return delta. The AMM swaps the rest. Fills split between plans in proportion to their tranches, so the swap path never loops over plans.
5. **Price.** The fill price is the best of spot, TWAP and the highest minimum price among the plans on sale, plus the pool's LP fee. By default (`maxPremiumBps = 0`) a fill only happens at spot, which is the AMM's own first-unit price. So the buyer pays no more than the pool alone would charge. After a price drop (spot below TWAP), nothing is filled.
6. **Exit.** Leaving takes a public exit notice plus the same cooling-off. The plan keeps selling during the notice, and the unsold tokens are returned at the end.

## Threat model

| # | Risk | Defence | Status | Tests |
|---|---|---|---|---|
| L1 | Buyers don't reach the Cooldown pool | Fills are at the pool's first-unit price, so a buyer is never worse off and is better off on larger buys (more tokens for the same payment). Hook to be submitted to Uniswap's routing allowlist | Built (pricing); allowlist pending | `testFuzz_BuyerNeverWorseOff_*`, `test_BigBuy_BuyerGetsMoreTokens` |
| L2 | The stream's creator cancels a Sablier stream and takes back the unvested tokens | Accept only non-cancelable streams | Planned (Sablier adapter) | — |
| L3 | Insider withdraws from Cooldown and dumps | No instant exit: public notice plus cooling-off. Only the registry can move tokens out of the hook | Built | `test_ExitNeedsNoticeAndCoolingOff`, `test_PendingPlan_ExitAlsoNeedsNotice`, `test_InsiderCannotTouchHookDirectly` |
| L4 | Only part of an allocation is enrolled | Each plan declares the insider's total allocation, so the enrolled share is public | Built (data); dashboard planned | — |
| L5 | Price manipulation: push spot down, then buy insider tokens cheap | No fill below TWAP. With a premium allowed, the fill is at TWAP, not spot. No fills until the oracle holds a full TWAP window | Built | `test_Manipulation_*`, `test_NoFill_BeforeTwapWindowHasPassed`, `test_NoFill_WhenOracleCannotHoldTheWindow` |
| L6 | Stale pool price after an outside move | Fill share and per-block cap limit exposure; minimum price as a floor. Optional Chainlink floor | Built (caps, floor); Chainlink planned | `test_BlockCap`, `test_Floor_*` |
| L7 | Wash buying to raise a volume cap | The cap is a share of the **28-epoch average** of organic buy volume, measured in `afterSwap`, which only sees the AMM's part of a swap, so fills never count. No sales until volume has been recorded. Wash buys pay the full LP fee | Built | `test_VolumeCap_*`, `test_OrganicVolume_*` |
| L8 | Several plans competing for fills | Each epoch's tranches are sized by pace, and fills and proceeds split by tranche. Late joiners don't share earlier proceeds | Built | `test_FillsSplitByPace`, `test_LateJoinerDoesNotShareEarlierProceeds`, `testFuzz_NothingCreatedOrLost` |
| — | Selling faster than the published pace | The hook only holds this epoch's tranches, at most one day of pace each. If nobody calls `rollover`, selling slows down rather than speeding up | Built | `test_PaceCapsSalesPerEpoch`, `test_NoRollover_SellingSlowsDown`, `test_AmendPace_OnlyAfterCoolingOff` |
| — | A stranger freezes a pool, by filling its plan slots or by setting a floor no one can sell under | Only insiders the admin approved can create plans. A plan asking above the market sits the epoch out and doesn't set the floor | Built | `test_OnlyApprovedInsidersCanCreatePlans`, `test_PlanAskingAboveMarket_SitsOutWithoutBlockingOthers` |
| L9 | LPs lose fee income on filled volume | Pay the LP-fee part of each fill to in-range LPs with `donate` | Planned. Today the buyer pays the LP fee on fills, and it goes to the insider | — |
| L10 | Gaming a plan by amending it at a good moment | Amendments take effect only after the cooling-off. Raising the minimum price is the one immediate change | Built | `test_AmendPending_RestartsCoolingOff`, `test_AmendMinPrice_OnlyAfterCoolingOff`, `test_RaiseMinPrice_IsImmediate` |
| L11 | Insider hedges with perps or sells OTC | Out of scope. Tokens inside Cooldown can only leave through the plan | Stated limit | — |
| L12 | Fee-on-transfer or rebasing tokens | Deposits are checked by balance difference and rejected if short | Built (check); test to come | — |
| L13 | Gas cost on the swap path | No loops over plans in `beforeSwap` | Built; gas report to come | — |
| L15 | `donate` reverts when no liquidity is in range, which would kill the whole buy | Check liquidity before donating | Planned with L9 | `test/spike/FillMechanics.t.sol` |
| L16 | Fills don't appear in the pool's `Swap` event | `HookSwap` event (OpenZeppelin `IHookEvents`) on every fill | Built | `test_HookSwapEventReportsFill` |
| — | Buyer's own price limit | No fill at a price outside the buyer's `sqrtPriceLimitX96` | Built | `test_RespectsBuyerPriceLimit` |

**Trust assumptions:**
- **Registry admin** (meant to be the token team). The admin registers pools, approves which insiders may create plans, and sets the fill parameters (fill share, premium, TWAP window, block cap, volume cap). The admin can't move anyone's tokens or proceeds, and revoking an insider doesn't affect their existing plans (`test_RevokingAnInsiderLeavesTheirPlansAlone`). But a careless setting, such as a very short TWAP window, weakens protection, and the admin can refuse to approve an insider.
- **Approved insiders share one floor.** The floor is the highest minimum price among the plans on sale, so one approved insider's minimum can hold back the others' sales on price dips within an epoch.
- **Rollover is permissionless.** Insiders have the incentive to call it. If nobody does, nothing breaks; selling just pauses after the current tranches.

## Code

| Path | What it is |
|---|---|
| `src/CooldownHook.sol` | The hook: partial fills, pricing, block cap, oracle, organic buy volume per epoch, inventory and proceeds per pool |
| `src/PlanRegistry.sol` | Approved insiders, plans, cooling-off, amendments, exit notices, epoch rollover (pace and volume caps), proceeds accounting, pool floor. Owns the hook |
| `test/` | Foundry tests, including the spike (`test/spike/`) that pinned down v4's delta signs, `Swap` event and `donate` behaviour |
| `research/q1/` | The unlock study: scripts, method, results |
| `docs/COOLDOWN.md` | Design notes and build plan |

## Build and test

```shell
git clone --recursive https://github.com/OlaGreat/cooldown-hook
cd cooldown-hook
forge build
forge test
```

## Partner integrations

None yet. Sablier Lockup is planned (only non-cancelable streams will be accepted), and this section will list the exact code locations once it's integrated.

## Credits

- [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (MIT): `BaseHook`, `BaseOracleHook` and its `Oracle` library (the TWAP), `CurrencySettler`, `IHookEvents`. Used in `src/CooldownHook.sol`
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) (MIT): `Ownable` (both contracts), `ReentrancyGuard` and `SafeERC20` (`src/PlanRegistry.sol`)
- [Uniswap v4-core](https://github.com/Uniswap/v4-core): `FullMath`, `TickMath`, `StateLibrary`, and the test utilities (`Deployers`)
- [Solmate](https://github.com/transmissions11/solmate): `MockERC20` in tests
- [forge-std](https://github.com/foundry-rs/forge-std)
- Data: [Sablier](https://sablier.com) Lockup contracts (on-chain events), [DefiLlama](https://defillama.com) prices, [eth-labels](https://github.com/dawsbot/eth-labels) address labels, Etherscan and PublicNode RPC
