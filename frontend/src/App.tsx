import { useEffect, useMemo, useState } from "react";
import { type Address, type PublicClient, type WalletClient, maxUint256, parseEventLogs, parseUnits, zeroAddress } from "viem";
import {
  type Deployment,
  MAX_SQRT_LIMIT,
  MIN_SQRT_LIMIT,
  adapterAbi,
  erc20Abi,
  hookAbi,
  loadDeployment,
  lockupAbi,
  poolKey,
  poolManagerEventsAbi,
  publicClientOf,
  registryAbi,
  sqrtPriceFor,
  swapRouterAbi,
  testClientOf,
  tickPrice,
  tokenPrice,
  connectWallet,
  devWallet,
  discoverWallets,
  type InjectedWallet,
} from "./chain";
import { type Plan, type Snapshot, useSnapshot } from "./state";
import { amt, chainDate, pct, price, rel, short } from "./format";

type Toast = { kind: "ok" | "err" | "info"; text: string };

export default function App() {
  const [d, setD] = useState<Deployment | null>(null);
  const [loadErr, setLoadErr] = useState<string | null>(null);
  const [who, setWho] = useState<string | null>(null); // dev account name, or null for browser wallet
  const [wallet, setWallet] = useState<WalletClient | null>(null);
  const [toast, setToast] = useState<Toast | null>(null);

  useEffect(() => {
    loadDeployment()
      .then((dep) => {
        setD(dep);
        if (dep.devAccounts) setWho(Object.keys(dep.devAccounts)[0]);
      })
      .catch((e) => setLoadErr((e as Error).message));
  }, []);

  const pc = useMemo(() => (d ? publicClientOf(d) : null), [d]);

  useEffect(() => {
    if (!d || !who) return;
    setWallet(devWallet(d, who));
  }, [d, who]);

  const me = (wallet?.account?.address ?? null) as Address | null;
  const { snap, error, bump } = useSnapshot(pc, d, me);

  if (loadErr) return <div className="empty">{loadErr}</div>;
  if (!d || !pc) return <div className="empty">Loading…</div>;

  const tx = async (label: string, run: (w: WalletClient) => Promise<`0x${string}`>) => {
    if (!wallet) return setToast({ kind: "err", text: "Connect a wallet first" });
    try {
      setToast({ kind: "info", text: `${label}…` });
      const hash = await run(wallet);
      const rc = await pc.waitForTransactionReceipt({ hash });
      if (rc.status !== "success") throw new Error("transaction reverted");
      setToast({ kind: "ok", text: `${label}: done` });
      bump();
      return rc;
    } catch (e) {
      // Show the wallet's own reason and which request failed, not just viem's summary.
      const err = e as { shortMessage?: string; details?: string; message: string; code?: number; cause?: { code?: number } };
      const m = err.shortMessage ?? err.message;
      const code = err.code ?? err.cause?.code;
      const method = /Request body: .*?"method":"([^"]+)"/s.exec(err.message)?.[1];
      const extra = [code !== undefined ? `code ${code}` : "", method ? `request ${method}` : "", err.details && err.details !== m ? err.details : ""]
        .filter(Boolean)
        .join(" · ");
      console.error(label, e);
      setToast({ kind: "err", text: `${label}: ${m.split("\n")[0]}${extra ? ` (${extra})` : ""}` });
      return null;
    }
  };

  const ctx: Ctx = { d, pc, wallet, me, snap: snap!, tx, bump, setToast };

  return (
    <div className="app">
      <Header d={d} snap={snap} who={who} setWho={setWho} setWallet={setWallet} setToast={setToast} me={me} />
      {toast && (
        <div className={`toast ${toast.kind}`} onClick={() => setToast(null)}>
          {toast.text}
        </div>
      )}
      {error && <div className="toast err">Read error: {error}</div>}
      {!snap ? (
        <div className="empty">Reading the chain…</div>
      ) : (
        <>
          <Kpis {...ctx} />
          <main className="grid">
            <section className="col wide">
              <PoolCard {...ctx} />
              <PlansCard {...ctx} />
              <ActivityCard {...ctx} />
            </section>
            <aside className="col">
              <TradeCard {...ctx} />
              <StreamCard {...ctx} />
              <InsiderCard {...ctx} />
              <KeeperCard {...ctx} />
              {d.devAccounts && <TimeCard {...ctx} />}
            </aside>
          </main>
        </>
      )}
      <footer>
        Hook {short(d.hook)} · Registry {short(d.registry)} · Adapter {short(d.adapter)} · Pool {short(d.demo.poolId)}
      </footer>
    </div>
  );
}

type Ctx = {
  d: Deployment;
  pc: PublicClient;
  wallet: WalletClient | null;
  me: Address | null;
  snap: Snapshot;
  tx: (label: string, run: (w: WalletClient) => Promise<`0x${string}`>) => Promise<unknown>;
  bump: () => void;
  setToast: (t: Toast | null) => void;
};

// ---------------------------------------------------------------- header and KPIs

// How far the chain clock is from this computer's clock, shown when it is more than an hour off (time travel on
// the local chain). Empty on a real network, where they agree.
function timeTravel(now: bigint): string {
  const off = Number(now) - Date.now() / 1000;
  if (Math.abs(off) < 3600) return "";
  const days = off / 86400;
  const span = Math.abs(days) >= 1 ? `${Math.abs(days).toFixed(1)}d` : `${Math.round(Math.abs(off) / 3600)}h`;
  return ` (${off > 0 ? "+" : "−"}${span} vs real time)`;
}

/** A duration in seconds as "3 days", "1 hour", "90 minutes". */
function span(secs: bigint): string {
  const s = Number(secs);
  const [n, unit] = s % 86400 === 0 ? [s / 86400, "day"] : s % 3600 === 0 ? [s / 3600, "hour"] : [Math.round(s / 60), "minute"];
  return `${n} ${unit}${n === 1 ? "" : "s"}`;
}

function Header(p: {
  d: Deployment;
  snap: Snapshot | null;
  who: string | null;
  setWho: (w: string | null) => void;
  setWallet: (w: WalletClient | null) => void;
  setToast: (t: Toast | null) => void;
  me: Address | null;
}) {
  const { d, snap } = p;
  const [choices, setChoices] = useState<InjectedWallet[] | null>(null);
  const pick = (w: InjectedWallet) => {
    setChoices(null);
    p.setToast({ kind: "info", text: `Waiting for ${w.info.name}: approve the request in the wallet…` });
    connectWallet(d, w.provider)
      .then((c) => {
        p.setWallet(c);
        p.setToast({ kind: "ok", text: `Connected ${short(c.account!.address)} with ${w.info.name} on ${d.network}` });
      })
      .catch((e) => p.setToast({ kind: "err", text: `${w.info.name}: ${(e as Error).message.split("\n")[0]}` }));
  };
  return (
    <header>
      {choices && (
        <div className="modal-bg" onClick={() => setChoices(null)}>
          <div className="modal" onClick={(e) => e.stopPropagation()}>
            <div className="card-h">
              <h2>Connect a wallet</h2>
              <button className="ghost" onClick={() => setChoices(null)}>Close</button>
            </div>
            {choices.length === 0 ? (
              <p className="sub">No wallet found in this browser. Install one (e.g. MetaMask, Rabby) and reload.</p>
            ) : (
              <div className="wallets">
                {choices.map((w) => (
                  <button key={w.info.uuid} className="wallet" onClick={() => pick(w)}>
                    {w.info.icon ? <img src={w.info.icon} alt="" /> : <span className="wallet-dot" />}
                    <span>{w.info.name}</span>
                  </button>
                ))}
              </div>
            )}
          </div>
        </div>
      )}
      <div className="brand">
        <span className="logo">❄</span>
        <div>
          <h1>Cooldown</h1>
          <p>Insider unlocks sold only into buys, under public plans</p>
        </div>
      </div>
      <div className="hdr-right">
        <span className="chip">{d.network}</span>
        {snap && (
          <span className="chip mono" title="Block timestamp of the latest block. Time-travel buttons move it forward.">
            Chain time {chainDate(snap.now)}
            {timeTravel(snap.now)}
          </span>
        )}
        {d.devAccounts ? (
          <select value={p.who ?? ""} onChange={(e) => p.setWho(e.target.value)}>
            {Object.keys(d.devAccounts).map((n) => (
              <option key={n} value={n}>
                Act as {n}
              </option>
            ))}
          </select>
        ) : (
          <button onClick={() => discoverWallets().then(setChoices)}>{p.me ? short(p.me) : "Connect wallet"}</button>
        )}
        {snap?.me && (
          <span className="chip mono">
            {short(snap.me.address)} · {amt(snap.me.token)} CDT · {amt(snap.me.quote)} dUSD
          </span>
        )}
      </div>
    </header>
  );
}

function Kpis({ snap }: Ctx) {
  const t0 = snap.cfg.tokenIsCurrency0;
  const enrolledPlans = snap.plans.filter((p) => p.declaredAllocation > 0n);
  const enrolled = enrolledPlans.reduce((s, p) => s + p.amount, 0n);
  const declared = enrolledPlans.reduce((s, p) => s + p.declaredAllocation, 0n);
  const avgPrice = snap.soldViaCooldown > 0n ? Number(snap.paidViaCooldown) / Number(snap.soldViaCooldown) : 0;
  const items: [string, string, string][] = [
    ["Pool price", price(tokenPrice(snap.spotSqrt, t0)), "dUSD per CDT"],
    ["Sold through Cooldown", amt(snap.soldViaCooldown), `CDT, avg ${price(avgPrice)} dUSD incl. LP fee`],
    ["On sale this epoch", amt(snap.inventory), "CDT in the hook"],
    ["Paid to LPs", amt(snap.lpFeesDonated), "dUSD, the LP fee on fills"],
    ["Organic buys (avg/epoch)", amt(snap.volAvg), `${snap.volEpochs} epochs recorded`],
    ["Insider supply enrolled", declared > 0n ? pct(Number(enrolled) / Number(declared)) : "—", "of declared allocations"],
  ];
  return (
    <div className="kpis">
      {items.map(([k, v, s]) => (
        <div className="kpi" key={k}>
          <span className="kpi-k">{k}</span>
          <span className="kpi-v">{v}</span>
          <span className="kpi-s">{s}</span>
        </div>
      ))}
    </div>
  );
}

// ---------------------------------------------------------------- pool

function PoolCard({ snap }: Ctx) {
  const t0 = snap.cfg.tokenIsCurrency0;
  const spot = tokenPrice(snap.spotSqrt, t0);
  const twap = snap.twapOk ? tickPrice(snap.twapTick, t0) : 0;
  const floor = snap.cfg.floorSqrtPriceX96 > 0n ? tokenPrice(snap.cfg.floorSqrtPriceX96, t0) : 0;
  const nextEpochAt = (snap.epoch + 1n) * snap.epochLength;
  const canRoll = snap.lastRolloverEpoch === null || snap.epoch > snap.lastRolloverEpoch;
  return (
    <div className="card">
      <div className="card-h">
        <h2>Pool</h2>
        <span className={`badge ${snap.fillOk ? "good" : "warn"}`}>
          {snap.fillOk ? "Fills on" : !snap.twapOk ? "Waiting for TWAP history" : "Fills paused (price below TWAP or floor)"}
        </span>
      </div>
      <div className="facts">
        <Fact k="Spot price" v={`${price(spot)} dUSD`} />
        <Fact k={`TWAP (${snap.cfg.twapWindow / 60} min)`} v={snap.twapOk ? `${price(twap)} dUSD` : "not enough history"} />
        <Fact k="Fill price" v={snap.fillOk ? `${price(tokenPrice(snap.fillSqrt, t0))} dUSD + ${snap.lpFee / 1e4}% LP fee` : "—"} />
        <Fact k="Plans' floor" v={floor ? `${price(floor)} dUSD` : "none"} />
        <Fact k="Share of each buy filled" v={pct(snap.cfg.fillBps / 1e4, 0)} />
        <Fact k="Max premium over spot" v={pct(snap.cfg.maxPremiumBps / 1e4, 2)} />
        <Fact k="Epoch" v={`#${snap.epoch} · next ${rel(nextEpochAt, snap.now)}`} />
        <Fact k="Rollover" v={canRoll ? "available now" : `done for this epoch`} />
        <Fact k="Organic buys this epoch" v={`${amt(snap.organicNow)} CDT`} />
        <Fact k="Proceeds held for plans" v={`${amt(snap.proceeds)} dUSD`} />
      </div>
    </div>
  );
}

function Fact({ k, v }: { k: string; v: string }) {
  return (
    <div className="fact">
      <span>{k}</span>
      <b>{v}</b>
    </div>
  );
}

// ---------------------------------------------------------------- plans

function planStatus(p: Plan, snap: Snapshot): { text: string; tone: string; detail: string } {
  if (p.status === 3) return { text: "Exited", tone: "muted", detail: "" };
  if (p.status === 1) {
    if (p.exitAt > 0n) return { text: "Leaving", tone: "warn", detail: `can exit ${rel(p.exitAt, snap.now)}` };
    if (snap.now >= p.activatesAt) return { text: "Ready to activate", tone: "info", detail: "cooling-off done" };
    return { text: "Cooling off", tone: "info", detail: `active ${rel(p.activatesAt, snap.now)}` };
  }
  if (p.exitAt > 0n)
    return { text: "Exit noticed", tone: "warn", detail: snap.now >= p.exitAt ? "can exit now" : `exit ${rel(p.exitAt, snap.now)}` };
  if (p.nextTermsAt > 0n) return { text: "On sale", tone: "good", detail: `new terms ${rel(p.nextTermsAt, snap.now)}` };
  if (p.shares > 0n) return { text: "On sale", tone: "good", detail: "" };
  if (p.reserve === 0n) return { text: "Sold out", tone: "muted", detail: "" };
  return { text: "Waiting", tone: "info", detail: "next rollover" };
}

function PlansCard(ctx: Ctx) {
  const { d, snap, tx, me } = ctx;
  const t0 = snap.cfg.tokenIsCurrency0;
  const streamPlan = snap.stream?.planId ?? 0n;
  const raise = (p: Plan) => {
    const v = window.prompt("New minimum price (dUSD per CDT)");
    if (!v) return;
    const s = sqrtPriceFor(Number(v), t0);
    if (p.owner === d.adapter && snap.stream) {
      tx("Raise minimum price", (w) =>
        w.writeContract({ address: d.adapter, abi: adapterAbi, functionName: "raiseMinPrice", args: [BigInt(snap.stream!.id), s], account: w.account!, chain: w.chain }),
      );
    } else {
      tx("Raise minimum price", (w) =>
        w.writeContract({ address: d.registry, abi: registryAbi, functionName: "raiseMinPrice", args: [BigInt(p.id), s], account: w.account!, chain: w.chain }),
      );
    }
  };
  const viaAdapter = (p: Plan) => p.owner === d.adapter && snap.stream !== null && BigInt(p.id) === streamPlan;
  const mine = (p: Plan) => (viaAdapter(p) ? snap.stream!.beneficiary === me : p.owner === me);
  const exitCall = (p: Plan, fn: "noticeExit" | "exit") =>
    viaAdapter(p)
      ? tx(fn === "exit" ? "Exit" : "Notice exit", (w) =>
          w.writeContract({ address: d.adapter, abi: adapterAbi, functionName: fn, args: [BigInt(snap.stream!.id)], account: w.account!, chain: w.chain }),
        )
      : tx(fn === "exit" ? "Exit" : "Notice exit", (w) =>
          w.writeContract({ address: d.registry, abi: registryAbi, functionName: fn, args: [BigInt(p.id)], account: w.account!, chain: w.chain }),
        );
  return (
    <div className="card">
      <div className="card-h">
        <h2>Plans</h2>
        <span className="sub">Cooling-off {span(snap.coolingOff)} · terms and exits are public</span>
      </div>
      {snap.plans.length === 0 ? (
        <p className="sub">No plans yet.</p>
      ) : (
        <table>
          <thead>
            <tr>
              <th>#</th>
              <th>Insider</th>
              <th>Status</th>
              <th className="r">Pace / day</th>
              <th className="r">Min price</th>
              <th className="r">Unsold</th>
              <th className="r">On sale</th>
              <th className="r">To claim</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            {snap.plans.map((p) => {
              const st = planStatus(p, snap);
              const minP = p.current.minSqrtPriceX96 > 0n ? price(tokenPrice(p.current.minSqrtPriceX96, t0)) : "none";
              return (
                <tr key={p.id}>
                  <td>{p.id}</td>
                  <td>{viaAdapter(p) ? `Sablier stream #${snap.stream!.id}` : short(p.owner)}</td>
                  <td>
                    <span className={`badge ${st.tone}`}>{st.text}</span>
                    {st.detail && <div className="sub">{st.detail}</div>}
                  </td>
                  <td className="r">{amt(p.current.maxPerDay)}</td>
                  <td className="r">{minP}</td>
                  <td className="r">{amt(p.remaining)}</td>
                  <td className="r">{amt(p.onSale)}</td>
                  <td className="r">{amt(p.claimable)}</td>
                  <td className="actions">
                    {p.status === 1 && snap.now >= p.activatesAt && p.exitAt === 0n && (
                      <button onClick={() => tx("Activate", (w) => w.writeContract({ address: d.registry, abi: registryAbi, functionName: "activate", args: [BigInt(p.id)], account: w.account!, chain: w.chain }))}>
                        Activate
                      </button>
                    )}
                    {p.claimable > 0n && (
                      <button onClick={() => tx("Claim", (w) => w.writeContract({ address: d.registry, abi: registryAbi, functionName: "claim", args: [BigInt(p.id)], account: w.account!, chain: w.chain }))}>
                        Claim
                      </button>
                    )}
                    {mine(p) && p.status !== 3 && p.exitAt === 0n && <button onClick={() => raise(p)}>Raise min</button>}
                    {mine(p) && p.status !== 3 && p.exitAt === 0n && (
                      <button className="ghost" onClick={() => exitCall(p, "noticeExit")}>
                        Notice exit
                      </button>
                    )}
                    {mine(p) && p.status !== 3 && p.exitAt > 0n && snap.now >= p.exitAt && (
                      <button className="ghost" onClick={() => exitCall(p, "exit")}>
                        Exit
                      </button>
                    )}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      )}
    </div>
  );
}

// ---------------------------------------------------------------- activity

const LABEL: Record<string, string> = {
  HookSwap: "Fill",
  PlanCreated: "Plan created",
  PlanActivated: "Plan activated",
  PlanToppedUp: "Plan topped up",
  Rollover: "Rollover",
  TrancheCut: "Tranche on sale",
  ExitNoticed: "Exit noticed",
  PlanExited: "Plan exited",
  ProceedsClaimed: "Proceeds paid",
  FloorUpdated: "Floor updated",
  PlanAmended: "Plan amended",
  MinPriceRaised: "Minimum raised",
  Enrolled: "Stream enrolled",
  Pulled: "Vested tokens pulled",
  Exited: "Stream exited",
  InventoryDeposited: "Tokens into the hook",
  InventoryWithdrawn: "Tokens out of the hook",
  ProceedsWithdrawn: "Proceeds out of the hook",
  PoolRegistered: "Pool registered",
  InsiderSet: "Insider approved",
};

function describe(name: string, a: Record<string, unknown>, snap: Snapshot): string {
  const t0 = snap.cfg.tokenIsCurrency0;
  switch (name) {
    case "HookSwap": {
      const [tok, pay] = t0 ? [a.amount0 as bigint, a.amount1 as bigint] : [a.amount1 as bigint, a.amount0 as bigint];
      const fee = (t0 ? a.hookLPfeeAmount1 : a.hookLPfeeAmount0) as bigint;
      return `${amt(-tok)} CDT sold from plans for ${amt(pay)} dUSD (${amt(fee)} to LPs)`;
    }
    case "TrancheCut":
      return `plan ${a.planId}: ${amt(a.tokens as bigint)} CDT`;
    case "Rollover":
      return `epoch ${a.epoch}: ${amt(a.offered as bigint)} CDT offered (wanted ${amt(a.wanted as bigint)})`;
    case "PlanCreated":
      return `plan ${a.planId}: ${amt(a.amount as bigint)} CDT`;
    case "ProceedsClaimed":
      return `plan ${a.planId}: ${amt(a.amount as bigint)} dUSD`;
    case "Pulled":
      return `stream ${a.streamId}: ${amt(a.amount as bigint)} CDT`;
    case "PlanExited":
      return `plan ${a.planId}: ${amt(a.tokensReturned as bigint)} CDT returned`;
    default:
      return a.planId !== undefined ? `plan ${a.planId}` : a.streamId !== undefined ? `stream ${a.streamId}` : "";
  }
}

function ActivityCard({ snap }: Ctx) {
  const items = snap.activity.filter((x) => LABEL[x.name]).slice(0, 30);
  return (
    <div className="card">
      <div className="card-h">
        <h2>Activity</h2>
        <span className="sub">Hook, registry and adapter events</span>
      </div>
      <ul className="feed">
        {items.map((it) => (
          <li key={it.key}>
            <span className={`dot ${it.name === "HookSwap" ? "good" : it.source}`} />
            <b>{LABEL[it.name]}</b>
            <span>{describe(it.name, it.args, snap)}</span>
            <span className="sub mono">block {it.block.toString()}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

// ---------------------------------------------------------------- trade

async function ensureAllowance(ctx: Ctx, w: WalletClient, token: Address, spender: Address) {
  const cur = (await ctx.pc.readContract({ address: token, abi: erc20Abi, functionName: "allowance", args: [w.account!.address, spender] })) as bigint;
  if (cur > 10n ** 30n) return;
  const h = await w.writeContract({ address: token, abi: erc20Abi, functionName: "approve", args: [spender, maxUint256], account: w.account!, chain: w.chain });
  await ctx.pc.waitForTransactionReceipt({ hash: h });
}

function TradeCard(ctx: Ctx) {
  const { d, snap, tx } = ctx;
  const [amount, setAmount] = useState("25");
  const [last, setLast] = useState<{ side: string; fromPlans: bigint; fromAmm: bigint; paid: bigint } | null>(null);
  const t0 = snap.cfg.tokenIsCurrency0;
  const key = poolKey(d);

  const trade = async (buy: boolean) => {
    const x = parseUnits(amount || "0", 18);
    if (x === 0n) return;
    const zeroForOne = buy ? !t0 : t0; // buying TOKEN = paying quote
    const rc = (await tx(buy ? "Buy CDT" : "Sell CDT", async (w) => {
      await ensureAllowance(ctx, w, buy ? d.demo.quote : d.demo.token, d.swapRouter);
      return w.writeContract({
        address: d.swapRouter,
        abi: swapRouterAbi,
        functionName: "swap",
        args: [key, { zeroForOne, amountSpecified: -x, sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_LIMIT : MAX_SQRT_LIMIT }, { takeClaims: false, settleUsingBurn: false }, "0x"],
        account: w.account!,
        chain: w.chain,
      });
    })) as { logs: Parameters<typeof parseEventLogs>[0]["logs"] } | null;
    if (!rc) return;
    const hookEv = parseEventLogs({ abi: hookAbi, logs: rc.logs, eventName: "HookSwap" }) as unknown as { args: Record<string, bigint> }[];
    const ammEv = parseEventLogs({ abi: poolManagerEventsAbi, logs: rc.logs, eventName: "Swap" }).filter((e) => e.args.id === d.demo.poolId);
    const fromPlans = hookEv.reduce((s, e) => s + -(t0 ? e.args.amount0 : e.args.amount1), 0n);
    const ammTok = ammEv.reduce((s, e) => s + (t0 ? e.args.amount0 : e.args.amount1), 0n);
    setLast({ side: buy ? "Bought" : "Sold", fromPlans: buy ? fromPlans : 0n, fromAmm: buy ? ammTok : -ammTok, paid: x });
  };

  return (
    <div className="card">
      <div className="card-h">
        <h2>Trade</h2>
        <span className="sub">Through Uniswap v4 (PoolSwapTest)</span>
      </div>
      <label className="field">
        Amount in (dUSD to buy, CDT to sell)
        <input value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" />
      </label>
      <div className="row">
        <button className="primary" onClick={() => trade(true)}>
          Buy CDT
        </button>
        <button onClick={() => trade(false)}>Sell CDT</button>
      </div>
      {last && (
        <div className="result">
          {last.side === "Bought" ? (
            <>
              <div>
                Paid <b>{amt(last.paid)} dUSD</b>, received <b>{amt(last.fromPlans + last.fromAmm)} CDT</b>
              </div>
              <div className="split">
                <span style={{ flex: Number(last.fromPlans) || 0.0001 }} className="bar plans">
                  {amt(last.fromPlans)} from plans
                </span>
                <span style={{ flex: Number(last.fromAmm) || 0.0001 }} className="bar amm">
                  {amt(last.fromAmm)} from the AMM
                </span>
              </div>
            </>
          ) : (
            <div>
              Sold <b>{amt(last.paid)} CDT</b> entirely through the AMM. Sells are never touched.
            </div>
          )}
        </div>
      )}
    </div>
  );
}

// ---------------------------------------------------------------- Sablier stream

function StreamCard(ctx: Ctx) {
  const { d, snap, tx, me } = ctx;
  const s = snap.stream;
  if (!s) return null;
  const enrolled = s.state !== 0;
  const pull = () =>
    tx("Pull vested tokens", async (w) => {
      const fee = (await ctx.pc.readContract({ address: d.sablierLockup, abi: lockupAbi, functionName: "calculateMinFeeWei", args: [BigInt(s.id)] })) as bigint;
      return w.writeContract({ address: d.adapter, abi: adapterAbi, functionName: "pull", args: [BigInt(s.id)], value: fee, account: w.account!, chain: w.chain });
    });
  const enroll = () =>
    tx("Enroll stream", async (w) => {
      const approved = (await ctx.pc.readContract({ address: d.sablierLockup, abi: lockupAbi, functionName: "getApproved", args: [BigInt(s.id)] })) as Address;
      if (approved !== d.adapter) {
        const h = await w.writeContract({ address: d.sablierLockup, abi: lockupAbi, functionName: "approve", args: [d.adapter, BigInt(s.id)], account: w.account!, chain: w.chain });
        await ctx.pc.waitForTransactionReceipt({ hash: h });
      }
      const fee = (await ctx.pc.readContract({ address: d.sablierLockup, abi: lockupAbi, functionName: "calculateMinFeeWei", args: [BigInt(s.id)] })) as bigint;
      return w.writeContract({
        address: d.adapter,
        abi: adapterAbi,
        functionName: "enroll",
        args: [BigInt(s.id), poolKey(d), s.deposited * 4n, { maxPerDay: parseUnits("1000", 18), minSqrtPriceX96: 0n, payout: w.account!.address }],
        value: fee,
        account: w.account!,
        chain: w.chain,
      });
    });
  const stateText = ["Not enrolled", "Enrolled", "Exit noticed", "Exited"][s.state];
  return (
    <div className="card">
      <div className="card-h">
        <h2>Sablier stream #{s.id}</h2>
        <span className={`badge ${enrolled ? "good" : "info"}`}>{stateText}</span>
      </div>
      <div className="facts">
        <Fact k="Vested, not yet pulled" v={`${amt(s.withdrawable)} CDT`} />
        <Fact k="Pulled so far" v={`${amt(s.withdrawn)} of ${amt(s.deposited)} CDT`} />
        <Fact k="Vesting ends" v={rel(s.endTime, snap.now)} />
        <Fact k="NFT holder" v={s.owner === d.adapter ? "Cooldown adapter" : short(s.owner)} />
        {s.planId > 0n && <Fact k="Feeds plan" v={`#${s.planId}`} />}
      </div>
      <div className="row">
        {enrolled && s.state !== 3 && (
          <button onClick={pull} disabled={s.withdrawable === 0n}>
            Pull vested into plan
          </button>
        )}
        {!enrolled && s.owner === me && (
          <button className="primary" onClick={enroll}>
            Enroll in Cooldown
          </button>
        )}
      </div>
    </div>
  );
}

// ---------------------------------------------------------------- insider: new plan

function InsiderCard(ctx: Ctx) {
  const { d, snap, tx } = ctx;
  const [amount, setAmount] = useState("10000");
  const [pace, setPace] = useState("500");
  const [minPrice, setMinPrice] = useState("");
  const [declared, setDeclared] = useState("40000");
  const t0 = snap.cfg.tokenIsCurrency0;
  if (!snap.me?.isInsider)
    return (
      <div className="card">
        <div className="card-h">
          <h2>New plan</h2>
        </div>
        <p className="sub">Only insiders the pool admin approved can create plans. Switch to the Insider account.</p>
      </div>
    );
  const create = () =>
    tx("Create plan", async (w) => {
      await ensureAllowance(ctx, w, d.demo.token, d.registry);
      return w.writeContract({
        address: d.registry,
        abi: registryAbi,
        functionName: "createPlan",
        args: [poolKey(d), parseUnits(amount, 18), parseUnits(declared || "0", 18), { maxPerDay: parseUnits(pace, 18), minSqrtPriceX96: sqrtPriceFor(Number(minPrice), t0), payout: w.account!.address }],
        account: w.account!,
        chain: w.chain,
      });
    });
  return (
    <div className="card">
      <div className="card-h">
        <h2>New plan</h2>
        <span className="sub">Public as soon as it's created</span>
      </div>
      <div className="form">
        <label className="field">
          Tokens to deposit (CDT)
          <input value={amount} onChange={(e) => setAmount(e.target.value)} inputMode="decimal" />
        </label>
        <label className="field">
          Pace (CDT per day)
          <input value={pace} onChange={(e) => setPace(e.target.value)} inputMode="decimal" />
        </label>
        <label className="field">
          Minimum price (dUSD, optional)
          <input value={minPrice} onChange={(e) => setMinPrice(e.target.value)} placeholder="none" inputMode="decimal" />
        </label>
        <label className="field">
          Your total allocation (CDT)
          <input value={declared} onChange={(e) => setDeclared(e.target.value)} inputMode="decimal" />
        </label>
      </div>
      <button className="primary" onClick={create}>
        Create plan
      </button>
      <p className="sub">It can be activated after a {span(snap.coolingOff)} cooling-off.</p>
    </div>
  );
}

// ---------------------------------------------------------------- keeper and time

function KeeperCard(ctx: Ctx) {
  const { d, snap, tx } = ctx;
  const canRoll = snap.lastRolloverEpoch === null || snap.epoch > snap.lastRolloverEpoch;
  const due = snap.plans.filter((p) => p.status === 1 && snap.now >= p.activatesAt && p.exitAt === 0n);
  return (
    <div className="card">
      <div className="card-h">
        <h2>Keeper</h2>
        <span className="sub">Anyone can call these</span>
      </div>
      <div className="row wrap">
        <button
          disabled={!canRoll}
          onClick={() => tx("Rollover", (w) => w.writeContract({ address: d.registry, abi: registryAbi, functionName: "rollover", args: [poolKey(d)], account: w.account!, chain: w.chain }))}
        >
          Rollover epoch {snap.epoch.toString()}
        </button>
        {due.map((p) => (
          <button key={p.id} onClick={() => tx(`Activate plan ${p.id}`, (w) => w.writeContract({ address: d.registry, abi: registryAbi, functionName: "activate", args: [BigInt(p.id)], account: w.account!, chain: w.chain }))}>
            Activate plan {p.id}
          </button>
        ))}
      </div>
      <p className="sub">Rollover credits proceeds and puts one day of each plan's pace on sale.</p>
    </div>
  );
}

function TimeCard(ctx: Ctx) {
  const { d, bump, setToast } = ctx;
  const tc = useMemo(() => testClientOf(d), [d]);
  const jump = async (secs: number, label: string) => {
    await tc.increaseTime({ seconds: secs });
    await tc.mine({ blocks: 1 });
    setToast({ kind: "ok", text: `Moved chain time forward ${label}` });
    bump();
  };
  const toNextEpoch = async () => {
    const s = ctx.snap;
    const secs = Number((s.epoch + 1n) * s.epochLength - s.now) + 60;
    await jump(secs, "to the next epoch");
  };
  return (
    <div className="card">
      <div className="card-h">
        <h2>Time travel</h2>
        <span className="sub">Local chain only</span>
      </div>
      <div className="row wrap">
        <button onClick={() => jump(600, "10 min")}>+10 min</button>
        <button onClick={() => jump(3600, "1 hour")}>+1 hour</button>
        <button onClick={() => jump(86400, "1 day")}>+1 day</button>
        <button onClick={() => jump(3 * 86400, "3 days")}>+3 days</button>
        <button onClick={toNextEpoch}>Next epoch</button>
      </div>
      {d.sablierLockup === zeroAddress && <p className="sub">No Sablier on this chain.</p>}
    </div>
  );
}
