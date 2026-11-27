import { formatUnits } from "viem";

/** 18-decimal amount, compact: 1,234.5 / 12.3k / 4.56M. */
export function amt(x: bigint | undefined, digits = 2): string {
  if (x === undefined) return "—";
  const n = Number(formatUnits(x, 18));
  const abs = Math.abs(n);
  if (abs >= 1e9) return (n / 1e9).toFixed(2) + "B";
  if (abs >= 1e6) return (n / 1e6).toFixed(2) + "M";
  if (abs >= 1e4) return (n / 1e3).toFixed(1) + "k";
  if (abs === 0) return "0";
  if (abs < 0.01) return n.toExponential(1);
  return n.toLocaleString(undefined, { maximumFractionDigits: digits });
}

export function price(p: number): string {
  if (!isFinite(p) || p === 0) return "—";
  if (p >= 1000) return p.toLocaleString(undefined, { maximumFractionDigits: 0 });
  if (p >= 1) return p.toFixed(4);
  return p.toPrecision(4);
}

export function pct(x: number, digits = 1): string {
  return isFinite(x) ? (x * 100).toFixed(digits) + "%" : "—";
}

/** "in 2d 4h" / "3h 10m ago", relative to chain time. */
export function rel(target: bigint, now: bigint): string {
  const d = Number(target - now);
  const s = Math.abs(d);
  const parts =
    s >= 86400
      ? `${Math.floor(s / 86400)}d ${Math.floor((s % 86400) / 3600)}h`
      : s >= 3600
        ? `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`
        : s >= 60
          ? `${Math.floor(s / 60)}m`
          : `${s}s`;
  return d >= 0 ? `in ${parts}` : `${parts} ago`;
}

export function short(a: string): string {
  return a.slice(0, 6) + "…" + a.slice(-4);
}

export function chainDate(ts: bigint): string {
  return new Date(Number(ts) * 1000).toISOString().replace("T", " ").slice(0, 16) + " UTC";
}
