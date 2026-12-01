# Cooldown

A Uniswap v4 hook that lets insider token unlocks (team, investor and treasury tokens) be sold **only into incoming buys**, under a public plan committed in advance. The idea borrows from the US Rule 144 volume limits and Rule 10b5-1 trading plans. It is inspired by them, not a way to comply with them.

Unlocked tokens can't be dumped into the pool. When someone buys, the hook fills part of the buy from insider inventory, at no less than the pool's own price and never below the recent average (TWAP). The rest of the buy goes through the AMM as normal. Sells are never touched.

Built for the UHI11 Uniswap Hookathon (Atrium).

> **Status:** the fill engine (`CooldownHook`), the plan rules (`PlanRegistry`) and the Sablier adapter are built, tested and **live on Base Sepolia** (source verified; see [Deploy](#deploy)). There is a React dashboard ([Dashboard](#dashboard)). Each defence below is marked as built or planned.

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
6. **LPs keep their fees.** The LP-fee part of every fill is donated to in-range LPs (`PoolManager.donate`), so LPs earn the same fee rate on filled volume as on AMM volume. The rest of the payment is held for the plans as ERC-6909 claims in the PoolManager, and paid out through `claim`.
7. **Exit.** Leaving takes a public exit notice plus the same cooling-off. The plan keeps selling during the notice, and the unsold tokens are returned at the end.

## Threat model

| # | Risk | Defence | Status | Tests |
|---|---|---|---|---|
| L1 | Buyers don't reach the Cooldown pool | Fills are at the pool's first-unit price, so a buyer is never worse off and is better off on larger buys (more tokens for the same payment). Uniswap's V4 Quoter quotes swaps through the hook, fill included (checked on Base Sepolia, see [Deploy](#deploy)). Routing allowlist submission to Uniswap Labs pending | Built (pricing, quoting); allowlist pending | `testFuzz_BuyerNeverWorseOff_*`, `test_BigBuy_BuyerGetsMoreTokens` |
| L2 | The stream's creator cancels a Sablier stream and takes back the unvested tokens | `SablierAdapter` accepts only non-cancelable streams (a team can make a stream non-cancelable with Sablier's `renounce`). Once enrolled, the insider can't withdraw from the stream directly | Built | `test_Enroll_RejectsCancelableStream_UntilRenounced`, `test_AfterEnroll_TeamCannotCancel`, `test_AfterEnroll_InsiderCannotWithdrawFromTheStream`, `test_Fork_RealStream_EnrollPullExit` |
| L3 | Insider withdraws from Cooldown and dumps | No instant exit: public notice plus cooling-off. Only the registry can move tokens out of the hook | Built | `test_ExitNeedsNoticeAndCoolingOff`, `test_PendingPlan_ExitAlsoNeedsNotice`, `test_InsiderCannotTouchHookDirectly` |
| L4 | Only part of an allocation is enrolled | Each plan declares the insider's total allocation, so the enrolled share is public | Built: the dashboard shows the enrolled share of declared allocations | — |
| L5 | Price manipulation: push spot down, then buy insider tokens cheap | No fill below TWAP. With a premium allowed, the fill is at TWAP, not spot. No fills until the oracle holds a full TWAP window | Built | `test_Manipulation_*`, `test_NoFill_BeforeTwapWindowHasPassed`, `test_NoFill_WhenOracleCannotHoldTheWindow` |
| L6 | Stale pool price after an outside move | Fill share and per-block cap limit exposure; minimum price as a floor. Optional Chainlink floor | Built (caps, floor); Chainlink planned | `test_BlockCap`, `test_Floor_*` |
| L7 | Wash buying to raise a volume cap | The cap is a share of the **28-epoch average** of organic buy volume, measured in `afterSwap`, which only sees the AMM's part of a swap, so fills never count. No sales until volume has been recorded. Wash buys pay the full LP fee | Built | `test_VolumeCap_*`, `test_OrganicVolume_*` |
| L8 | Several plans competing for fills | Each epoch's tranches are sized by pace, and fills and proceeds split by tranche. Late joiners don't share earlier proceeds | Built | `test_FillsSplitByPace`, `test_LateJoinerDoesNotShareEarlierProceeds`, `testFuzz_NothingCreatedOrLost` |
| — | Selling faster than the published pace | The hook only holds this epoch's tranches, at most one day of pace each. If nobody calls `rollover`, selling slows down rather than speeding up | Built | `test_PaceCapsSalesPerEpoch`, `test_NoRollover_SellingSlowsDown`, `test_AmendPace_OnlyAfterCoolingOff` |
| — | A stranger freezes a pool, by filling its plan slots or by setting a floor no one can sell under | Only insiders the admin approved can create plans. A plan asking above the market sits the epoch out and doesn't set the floor | Built | `test_OnlyApprovedInsidersCanCreatePlans`, `test_PlanAskingAboveMarket_SitsOutWithoutBlockingOthers` |
| L9 | LPs lose fee income on filled volume | The LP-fee part of each fill is donated to in-range LPs. LPs earn the same fee rate on filled volume as on AMM volume | Built | `test_FullFill_DonationIsExactlyTheLpFeePart`, `test_LpCollectsTheDonation`, `testFuzz_LpsEarn*` |
| L10 | Gaming a plan by amending it at a good moment | Amendments take effect only after the cooling-off. Raising the minimum price is the one immediate change | Built | `test_AmendPending_RestartsCoolingOff`, `test_AmendMinPrice_OnlyAfterCoolingOff`, `test_RaiseMinPrice_IsImmediate` |
| L11 | Insider hedges with perps or sells OTC | Out of scope. Tokens inside Cooldown can only leave through the plan | Stated limit | — |
| L12 | Fee-on-transfer or rebasing tokens | Deposits are checked by balance difference and rejected if short | Built (fee-on-transfer); rebasing tokens not supported | `test_Deposit_FeeOnTransferToken_Reverts`, `test_CreatePlan_FeeOnTransferToken_Reverts` |
| L13 | Gas cost on the swap path | No loops over plans in `beforeSwap`. Measured on equal liquidity (one swap per transaction, via `PoolSwapTest`): buy on a pool without a hook 120k gas; Cooldown pool, no fill 197k; Cooldown pool, 30% filled 301k; sell on a Cooldown pool 157k | Built | `test/CooldownHook.Gas.t.sol` |
| L15 | `donate` reverts when no liquidity is in range, which would kill the whole buy | Donate only when liquidity is in range; otherwise the plan keeps that part | Built | `test_NoLiquidityInRange_BuyStillWorks_PlanKeepsTheFee` |
| — | A fill payment larger than the PoolManager's current balance of the quote currency (found by our tests): mid-swap the buyer hasn't paid yet | Fill payments are taken as ERC-6909 claims, not tokens; they're turned into tokens only at payout | Built | `test_FillPaymentLargerThanPoolManagerBalance`, `test_ExtremeHighPrice_*` |
| — | Re-entry through a payout address (ETH payouts) | Every state-changing registry call is guarded | Built | `test_NativeQuote_PayoutCannotReenter` |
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
| `src/SablierAdapter.sol` | Puts Sablier vesting streams under Cooldown plans (see Partner integrations) |
| `src/PlanRegistry.sol` | Approved insiders, plans, cooling-off, amendments, exit notices, epoch rollover (pace and volume caps), proceeds accounting, pool floor. Owns the hook |
| `test/` | Foundry tests: unit and edge-case suites for the hook and registry, LP fee share, pricing math over the full v4 price range (`CooldownHook.Math.t.sol`), invariant tests driving random sequences of buys, sells, time jumps and plan actions (`test/invariant/`), and the spike (`test/spike/`) that pinned down v4's delta signs, `Swap` event and `donate` behaviour |
| `research/q1/` | The unlock study: scripts, method, results |
| `docs/COOLDOWN.md` | Design notes and build plan |

## Build and test

```shell
git clone --recursive https://github.com/OlaGreat/cooldown-hook
cd cooldown-hook
forge build
forge test
```

214 tests: 213 pass, and the fork test is skipped unless `BASE_RPC_URL` is set. Coverage of `src/` (`forge coverage`): 99.8% of lines, 98.7% of statements, 93.6% of branches, 100% of functions.

## Deploy

Two Foundry scripts. The addresses below were checked on-chain on 2026-11-25.

```shell
# 1. CooldownHook (CREATE2-mined so its address carries the hook flags), PlanRegistry, SablierAdapter
POOL_MANAGER=0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408 \
SABLIER_LOCKUP=0xA65A1ecEf02C2B9BDc604951c6A6D02335D4532e \
forge script script/DeployCooldown.s.sol --rpc-url https://sepolia.base.org --broadcast --account <your keystore>

# 2. Demo: two demo tokens, a seeded Cooldown pool registered with the registry, insiders approved,
#    and a 90-day non-cancelable Sablier stream of the demo token to the deployer
LIQUIDITY_ROUTER=0x37429cd17cb1454c34e7f50b09725202fd533039 \
forge script script/SetupDemo.s.sol --rpc-url https://sepolia.base.org --broadcast --account <your keystore>
```

Both scripts write their addresses to `deployments/<chainId>.json` and `deployments/<chainId>-demo.json`.

| Base Sepolia (84532) | Address |
|---|---|
| Uniswap v4 PoolManager | `0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408` |
| Uniswap v4 PoolModifyLiquidityTest / PoolSwapTest | `0x37429cd17cb1454c34e7f50b09725202fd533039` / `0x8b5bcc363dde2614281ad875bad385e0a785d3b9` |
| Sablier Lockup v4.0 | `0xA65A1ecEf02C2B9BDc604951c6A6D02335D4532e` |

**Live on Base Sepolia** (deployed 2026-11-30, source verified on Basescan). For the demo, cooling-off and epochs are 1 hour each (the defaults are 3 days and 1 day); the rules are the same.

| Contract | Address |
|---|---|
| CooldownHook | [`0x1A88e509Be5765a46D7616f0A1053Ece21a650C8`](https://sepolia.basescan.org/address/0x1A88e509Be5765a46D7616f0A1053Ece21a650C8#code) |
| PlanRegistry | [`0xbb7dE6894C5A357913E531a667C4Ee40D4780229`](https://sepolia.basescan.org/address/0xbb7dE6894C5A357913E531a667C4Ee40D4780229#code) |
| SablierAdapter | [`0x5F9F5CF6E77FBa3a5c5319C300aFBe247bAfe716`](https://sepolia.basescan.org/address/0x5F9F5CF6E77FBa3a5c5319C300aFBe247bAfe716#code) |
| Demo pool (CDT/dUSD, 0.3%) | pool ID `0xf0b470534e76b165952efc64b7b7db4c066985e8e38bb62ef99951dfdfbc5f27`; CDT `0x5427F7d70E30479CE79Ad7E77fdD003E26225ca7`, dUSD `0x984b56488B3e5c95f1B3C4A682f6802d83045602`; Sablier stream 215 enrolled |

Live run on 2026-11-30 (UTC): both demo plans were activated at 14:02 after the 1-hour cooling-off and the epoch rolled over, putting 87.06 CDT on sale (83.33 from the direct plan, one hour of its 2,000 CDT/day pace, and 3.73 from the Sablier stream's plan). Three buys followed:

| Buy | CDT received | From plans | From the AMM | Transaction |
|---|---:|---:|---:|---|
| 40 dUSD | 39.88 | 11.96 (30%) | 27.91 | [`0xb576a073…`](https://sepolia.basescan.org/tx/0xb576a073185b59420d1c2a570f1901c0687d71a92a473480aceed1e220db1818) |
| 120 dUSD | 119.62 | 35.89 (30%) | 83.73 | [`0x10e0839e…`](https://sepolia.basescan.org/tx/0x10e0839e0a9258625ba8dbb15fc8ae69659309b259a3441322c2cf4071649561) |
| 25 dUSD | 24.92 | 7.48 (30%) | 17.44 | [`0x880a45c5…`](https://sepolia.basescan.org/tx/0x880a45c5dfaedc9877703f7787f3cdca8ad775443b48551724b72819ccd48f06) |

55.33 CDT were sold through Cooldown for the plans, and 0.1665 dUSD (0.3% of the 55.5 dUSD filled) was donated to LPs.

**Router quoting.** Uniswap's V4 Quoter on Base Sepolia (`0x5e6B8B8AFA7e5CEF6C09dd2A67aBA9FB12C75623`, from Uniswap's deployments page) quotes buys through the hook. At block 65,880,840 it quoted 49.833925813003735892 CDT for 50 dUSD, the same to the wei as a simulated swap at that block, and that swap took 14.95 CDT from the plans.

To run the dashboard against it: `script/frontend-config.sh 84532 https://base-sepolia-rpc.publicnode.com 65605000 "Base Sepolia"`, then `cd frontend && pnpm dev`.

Rehearsed end to end on a local fork of Base Sepolia, against these real contracts:
1. Deploy and run the demo setup.
2. Enrol the demo stream through the adapter.
3. Wait out the cooling-off, activate, then roll over: one day of pace goes on sale.
4. Buy 10 dUSD of the token. 30% of the buy was filled from the plan: 2.991 tokens sold, 2.991 dUSD to the plan, and 0.009 dUSD (the 0.3% LP fee) donated to LPs.
5. Claim the proceeds.

## Dashboard

[`frontend/`](frontend) is a React + viem dashboard. It shows the pool (spot price, TWAP, fill price, floor, epoch), every plan with its cooling-off and exit timers, the Sablier stream, fills split between plans and the AMM, the LP fees paid, and the share of insider supply enrolled. It has buttons for every action: buy and sell, create a plan, enrol and pull a stream, activate, roll over, claim, raise the minimum price, notice exit and exit.

Run it locally against a fork of Base Sepolia, with Cooldown deployed and some activity seeded:

```shell
script/devnet.sh                          # Anvil fork (chain 31337) + deploy + seed; keep it running
cd frontend && pnpm install && pnpm dev   # http://127.0.0.1:5173
```

On the local chain, the dashboard acts as Anvil's test accounts (Insider, Buyer, Keeper) and has time-travel buttons, so cooling-offs and epochs can be shown in a demo. On a real network it uses the browser wallet.

## Partner integrations

**Sablier Lockup v4.0**: vesting streams flow into Cooldown plans instead of insiders' wallets.

- [`src/SablierAdapter.sol`](src/SablierAdapter.sol):
  - `enroll` (line 113) takes a stream in two ways. In transfer mode the insider moves the stream NFT in; in direct mode the team streams straight to the adapter and names the beneficiary with `assignBeneficiary`. It rejects cancelable streams (line 121), streams of another token, and beneficiaries the registry hasn't approved.
  - `pull` (line 157), callable by anyone, withdraws what has vested with `withdraw{value: fee}` (line 171), paying Sablier's `calculateMinFeeWei`. `_route` (line 182) puts it into the plan: it creates the plan on the first pull and uses `PlanRegistry.topUp` after that.
  - `exit` (line 234) runs after the plan's notice and cooling-off. It returns unsold tokens and hands back the stream NFT if it is transferable; otherwise later vesting is forwarded to the beneficiary.
- [`src/interfaces/ISablierLockupMinimal.sol`](src/interfaces/ISablierLockupMinimal.sol): the Lockup functions used, with the behaviour each relies on. Checked against Sablier's source (`sablier-labs/evm-monorepo`, tag `lockup@v4.0`).
- Tests: [`test/SablierAdapter.t.sol`](test/SablierAdapter.t.sol) (32 tests, with a test double that copies Lockup v4.0's withdraw, fee, transfer and cancel rules) and [`test/fork/SablierAdapter.fork.t.sol`](test/fork/SablierAdapter.fork.t.sol). The fork test uses the real Lockup v4.0 (`0xc19a09A6…5c07C0A`) and Uniswap v4 PoolManager on Base, and a live vesting stream: it enrols, pulls and exits. Run it with `BASE_RPC_URL=<archive RPC> forge test --match-path "test/fork/*"`; without the variable it is skipped.

## Credits

- [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (MIT): `BaseHook`, `BaseOracleHook` and its `Oracle` library (the TWAP), `CurrencySettler`, `IHookEvents`. Used in `src/CooldownHook.sol`
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) (MIT): `Ownable` (both contracts), `ReentrancyGuard` and `SafeERC20` (`src/PlanRegistry.sol`)
- [Uniswap v4-core](https://github.com/Uniswap/v4-core): `FullMath`, `TickMath`, `StateLibrary`, and the test utilities (`Deployers`)
- [Solmate](https://github.com/transmissions11/solmate): `MockERC20` in tests
- [forge-std](https://github.com/foundry-rs/forge-std)
- [Sablier](https://sablier.com) Lockup v4.0: the integration in `src/SablierAdapter.sol`, written against its published interfaces
- Data: [Sablier](https://sablier.com) Lockup contracts (on-chain events), [DefiLlama](https://defillama.com) prices, [eth-labels](https://github.com/dawsbot/eth-labels) address labels, Etherscan and PublicNode RPC
