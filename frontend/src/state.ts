import { useEffect, useRef, useState } from "react";
import { type Address, type Hex, type PublicClient, zeroAddress } from "viem";
import {
  type Deployment,
  adapterAbi,
  erc20Abi,
  hookAbi,
  lockupAbi,
  poolKey,
  registryAbi,
  stateViewAbi,
} from "./chain";

export type Terms = { maxPerDay: bigint; minSqrtPriceX96: bigint; payout: Address };
export type Plan = {
  id: number;
  owner: Address;
  status: number; // 0 None, 1 Pending, 2 Active, 3 Exited
  activatesAt: bigint;
  exitAt: bigint;
  nextTermsAt: bigint;
  amount: bigint;
  declaredAllocation: bigint;
  reserve: bigint;
  owed: bigint;
  terms: Terms;
  nextTerms: Terms;
  shares: bigint;
  remaining: bigint;
  onSale: bigint;
  claimable: bigint;
  current: Terms;
};

export type ActivityItem = {
  key: string;
  block: bigint;
  name: string;
  args: Record<string, unknown>;
  source: "hook" | "registry" | "adapter";
  tx: Hex;
};

export type Snapshot = {
  block: bigint;
  now: bigint;
  cfg: {
    enabled: boolean;
    tokenIsCurrency0: boolean;
    fillBps: number;
    maxPremiumBps: number;
    twapWindow: number;
    blockCap: bigint;
    floorSqrtPriceX96: bigint;
  };
  inventory: bigint;
  proceeds: bigint;
  lpFeesDonated: bigint;
  epoch: bigint;
  epochLength: bigint;
  organicNow: bigint;
  volAvg: bigint;
  volEpochs: bigint;
  spotSqrt: bigint;
  tick: number;
  lpFee: number;
  liquidity: bigint;
  fillSqrt: bigint;
  fillOk: boolean;
  twapTick: number;
  twapOk: boolean;
  coolingOff: bigint;
  plans: Plan[];
  stream: {
    id: number;
    owner: Address;
    withdrawable: bigint;
    deposited: bigint;
    withdrawn: bigint;
    endTime: bigint;
    planId: bigint;
    beneficiary: Address;
    state: number; // adapter enrollment state: 0 None, 1 Enrolled, 2 Exiting, 3 Exited
    held: bigint;
  } | null;
  me: { address: Address; eth: bigint; token: bigint; quote: bigint; isInsider: boolean } | null;
  activity: ActivityItem[];
  lastRolloverEpoch: bigint | null;
  soldViaCooldown: bigint;
  paidViaCooldown: bigint;
};

const asNum = (x: unknown) => Number(x as bigint | number);

async function readAll(pc: PublicClient, d: Deployment, me: Address | null): Promise<Snapshot> {
  const key = poolKey(d);
  const pid = d.demo.poolId;
  const r = <T,>(address: Address, abi: typeof hookAbi, functionName: string, args: unknown[] = []) =>
    pc.readContract({ address, abi, functionName, args }) as Promise<T>;

  const blk = await pc.getBlock();
  const now = blk.timestamp;
  const [cfgRaw, bookRaw, lpFees, epochLength, slot0, liquidity, fillRaw, coolingOff, nextPlanId, volRaw] =
    await Promise.all([
      r<readonly unknown[]>(d.hook, hookAbi, "configs", [pid]),
      r<readonly bigint[]>(d.hook, hookAbi, "books", [pid]),
      r<bigint>(d.hook, hookAbi, "lpFeesDonated", [pid]),
      r<bigint>(d.hook, hookAbi, "EPOCH_LENGTH"),
      pc.readContract({ address: d.stateView, abi: stateViewAbi, functionName: "getSlot0", args: [pid] }),
      pc.readContract({ address: d.stateView, abi: stateViewAbi, functionName: "getLiquidity", args: [pid] }),
      r<readonly [bigint, boolean]>(d.hook, hookAbi, "fillSqrtPrice", [key]),
      r<bigint>(d.registry, registryAbi, "coolingOff"),
      r<bigint>(d.registry, registryAbi, "nextPlanId"),
      r<readonly [bigint, bigint]>(d.registry, registryAbi, "volumeAverage", [pid]),
    ]);
  const epoch = now / epochLength;
  const cfg = {
    enabled: cfgRaw[0] as boolean,
    tokenIsCurrency0: cfgRaw[1] as boolean,
    fillBps: asNum(cfgRaw[2]),
    maxPremiumBps: asNum(cfgRaw[3]),
    twapWindow: asNum(cfgRaw[4]),
    blockCap: cfgRaw[5] as bigint,
    floorSqrtPriceX96: cfgRaw[6] as bigint,
  };
  const [organicNow, twapRaw] = await Promise.all([
    r<bigint>(d.hook, hookAbi, "organicBuyVolume", [pid, epoch]),
    r<readonly [number, boolean]>(d.hook, hookAbi, "twapTick", [key, cfg.twapWindow]),
  ]);

  const ids = Array.from({ length: Number(nextPlanId) - 1 }, (_, i) => i + 1);
  const plans = await Promise.all(
    ids.map(async (id) => {
      const [p, remaining, onSale, claimable, current] = await Promise.all([
        r<Record<string, unknown>>(d.registry, registryAbi, "getPlan", [BigInt(id)]),
        r<bigint>(d.registry, registryAbi, "remaining", [BigInt(id)]),
        r<bigint>(d.registry, registryAbi, "onSale", [BigInt(id)]),
        r<bigint>(d.registry, registryAbi, "claimable", [BigInt(id)]),
        r<Terms>(d.registry, registryAbi, "currentTerms", [BigInt(id)]),
      ]);
      return {
        id,
        owner: p.owner as Address,
        status: asNum(p.status),
        activatesAt: p.activatesAt as bigint,
        exitAt: p.exitAt as bigint,
        nextTermsAt: p.nextTermsAt as bigint,
        amount: p.amount as bigint,
        declaredAllocation: p.declaredAllocation as bigint,
        reserve: p.reserve as bigint,
        owed: p.owed as bigint,
        terms: p.terms as Terms,
        nextTerms: p.nextTerms as Terms,
        shares: p.shares as bigint,
        remaining,
        onSale,
        claimable,
        current,
      } satisfies Plan;
    }),
  );

  let stream: Snapshot["stream"] = null;
  if (d.sablierLockup !== zeroAddress && d.demo.streamId) {
    const sid = BigInt(d.demo.streamId);
    const lr = <T,>(fn: string) =>
      pc.readContract({ address: d.sablierLockup, abi: lockupAbi, functionName: fn as never, args: [sid] as never }) as Promise<T>;
    const [owner, withdrawable, deposited, withdrawn, endTime, enr] = await Promise.all([
      lr<Address>("ownerOf"),
      lr<bigint>("withdrawableAmountOf"),
      lr<bigint>("getDepositedAmount"),
      lr<bigint>("getWithdrawnAmount"),
      lr<number>("getEndTime"),
      r<Record<string, unknown>>(d.adapter, adapterAbi, "getEnrollment", [sid]),
    ]);
    stream = {
      id: d.demo.streamId,
      owner,
      withdrawable,
      deposited,
      withdrawn,
      endTime: BigInt(endTime),
      planId: enr.planId as bigint,
      beneficiary: enr.beneficiary as Address,
      state: asNum(enr.state),
      held: enr.held as bigint,
    };
  }

  let meInfo: Snapshot["me"] = null;
  if (me) {
    const [eth, token, quote, isInsider] = await Promise.all([
      pc.getBalance({ address: me }),
      pc.readContract({ address: d.demo.token, abi: erc20Abi, functionName: "balanceOf", args: [me] }),
      pc.readContract({ address: d.demo.quote, abi: erc20Abi, functionName: "balanceOf", args: [me] }),
      r<boolean>(d.registry, registryAbi, "isInsider", [pid, me]),
    ]);
    meInfo = { address: me, eth, token, quote, isInsider };
  }

  return {
    block: blk.number,
    now,
    cfg,
    inventory: bookRaw[0],
    proceeds: bookRaw[1],
    lpFeesDonated: lpFees,
    epoch,
    epochLength,
    organicNow,
    volAvg: volRaw[0],
    volEpochs: volRaw[1],
    spotSqrt: slot0[0],
    tick: slot0[1],
    lpFee: slot0[3],
    liquidity,
    fillSqrt: fillRaw[0],
    fillOk: fillRaw[1],
    twapTick: Number(twapRaw[0]),
    twapOk: twapRaw[1],
    coolingOff,
    plans,
    stream,
    me: meInfo,
    activity: [],
    lastRolloverEpoch: null,
    soldViaCooldown: 0n,
    paidViaCooldown: 0n,
  };
}

// Public RPCs cap how many blocks one log query may cover (PublicNode: 50,000; Base Sepolia makes 5 blocks a
// second, so that's under 3 hours). Logs are read once in chunks, kept here, and after that only new blocks are read.
const LOG_CHUNK = 45_000n;
const logCache = new Map<string, { scannedTo: bigint; items: ActivityItem[] }>();

async function readActivity(pc: PublicClient, d: Deployment) {
  const id = `${d.chainId}:${d.hook}:${d.fromBlock}`;
  const cache = logCache.get(id) ?? { scannedTo: BigInt(d.fromBlock) - 1n, items: [] };
  logCache.set(id, cache);
  const head = await pc.getBlockNumber();
  while (cache.scannedTo < head) {
    const fromBlock = cache.scannedTo + 1n;
    const toBlock = fromBlock + LOG_CHUNK - 1n < head ? fromBlock + LOG_CHUNK - 1n : head;
    const [h, g, a] = await Promise.all([
      pc.getContractEvents({ address: d.hook, abi: hookAbi, fromBlock, toBlock }),
      pc.getContractEvents({ address: d.registry, abi: registryAbi, fromBlock, toBlock }),
      pc.getContractEvents({ address: d.adapter, abi: adapterAbi, fromBlock, toBlock }),
    ]);
    cache.items.push(...tagAll(h, g, a));
    cache.scannedTo = toBlock; // progress is kept even if a later chunk fails
  }
  const all = [...cache.items];
  all.sort((x, y) => (x.block === y.block ? x.key.localeCompare(y.key) : Number(y.block - x.block)));
  return all;
}

type Logs = Awaited<ReturnType<PublicClient["getContractEvents"]>>;

function tagAll(h: Logs, g: Logs, a: Logs): ActivityItem[] {
  const tag = (src: ActivityItem["source"]) => (l: Logs[number]): ActivityItem => ({
    key: `${l.transactionHash}:${l.logIndex}`,
    block: l.blockNumber ?? 0n,
    name: (l as unknown as { eventName: string }).eventName,
    args: ((l as unknown as { args: Record<string, unknown> }).args ?? {}) as Record<string, unknown>,
    source: src,
    tx: l.transactionHash as Hex,
  });
  return [...h.map(tag("hook")), ...g.map(tag("registry")), ...a.map(tag("adapter"))].filter(
    (x) => !["OwnershipTransferred", "IncreaseObservationCardinalityNext", "PoolConfigured"].includes(x.name),
  );
}

/** Polls the chain; `bump()` forces an immediate refresh after a transaction. */
export function useSnapshot(pc: PublicClient | null, d: Deployment | null, me: Address | null) {
  const [snap, setSnap] = useState<Snapshot | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);
  const busy = useRef(false);

  useEffect(() => {
    if (!pc || !d) return;
    let alive = true;
    const run = async () => {
      if (busy.current) return;
      busy.current = true;
      try {
        const [s, activity] = await Promise.all([readAll(pc, d, me), readActivity(pc, d)]);
        let sold = 0n;
        let paid = 0n;
        let lastRoll: bigint | null = null;
        for (const it of activity) {
          if (it.name === "HookSwap") {
            const a0 = it.args.amount0 as bigint;
            const a1 = it.args.amount1 as bigint;
            const [tok, pay] = d.demo.tokenIsCurrency0 ? [a0, a1] : [a1, a0];
            sold += -tok;
            paid += pay;
          }
          if (it.name === "Rollover" && lastRoll === null) lastRoll = it.args.epoch as bigint;
        }
        if (alive) {
          setSnap({ ...s, activity, soldViaCooldown: sold, paidViaCooldown: paid, lastRolloverEpoch: lastRoll });
          setError(null);
        }
      } catch (e) {
        if (alive) setError((e as Error).message.split("\n")[0]);
      } finally {
        busy.current = false;
      }
    };
    run();
    const t = setInterval(run, 2500);
    return () => {
      alive = false;
      clearInterval(t);
    };
  }, [pc, d, me, tick]);

  return { snap, error, bump: () => setTick((x) => x + 1) };
}
