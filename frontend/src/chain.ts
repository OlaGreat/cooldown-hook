import {
  type Abi,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type WalletClient,
  createPublicClient,
  createTestClient,
  createWalletClient,
  custom,
  defineChain,
  http,
  parseAbi,
  getAddress,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import hookAbiJson from "./abi/CooldownHook.json";
import registryAbiJson from "./abi/PlanRegistry.json";
import adapterAbiJson from "./abi/SablierAdapter.json";
import swapAbiJson from "./abi/PoolSwapTest.json";

export const hookAbi = hookAbiJson as Abi;
export const registryAbi = registryAbiJson as Abi;
export const adapterAbi = adapterAbiJson as Abi;
export const swapRouterAbi = swapAbiJson as Abi;

export const erc20Abi = parseAbi([
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function symbol() view returns (string)",
]);

// Sablier Lockup v4.0, the functions the dashboard reads (see src/interfaces/ISablierLockupMinimal.sol).
export const lockupAbi = parseAbi([
  "function ownerOf(uint256) view returns (address)",
  "function approve(address,uint256)",
  "function getApproved(uint256) view returns (address)",
  "function withdrawableAmountOf(uint256) view returns (uint128)",
  "function calculateMinFeeWei(uint256) view returns (uint256)",
  "function isCancelable(uint256) view returns (bool)",
  "function getDepositedAmount(uint256) view returns (uint128)",
  "function getWithdrawnAmount(uint256) view returns (uint128)",
  "function getEndTime(uint256) view returns (uint40)",
]);

// Uniswap v4 StateView and the PoolManager's Swap event.
export const stateViewAbi = parseAbi([
  "function getSlot0(bytes32 poolId) view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)",
  "function getLiquidity(bytes32 poolId) view returns (uint128)",
]);
export const poolManagerEventsAbi = parseAbi([
  "event Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)",
]);

export type Deployment = {
  chainId: number;
  network: string;
  rpc: string;
  poolManager: Address;
  hook: Address;
  registry: Address;
  adapter: Address;
  sablierLockup: Address;
  swapRouter: Address;
  stateView: Address;
  fromBlock: number;
  coolingOff: number;
  epochLength: number;
  demo: {
    token: Address;
    quote: Address;
    tokenIsCurrency0: boolean;
    poolId: Hex;
    fee: number;
    tickSpacing: number;
    streamId: number;
  };
  devAccounts?: Record<string, Hex>; // local chain only
};

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address };

export function poolKey(d: Deployment): PoolKey {
  const { token, quote, tokenIsCurrency0, fee, tickSpacing } = d.demo;
  return {
    currency0: tokenIsCurrency0 ? token : quote,
    currency1: tokenIsCurrency0 ? quote : token,
    fee,
    tickSpacing,
    hooks: d.hook,
  };
}

export async function loadDeployment(): Promise<Deployment> {
  // deployments.json is written locally (script/devnet.sh or script/frontend-config.sh) and not committed; a hosted
  // build has only the committed Base Sepolia file.
  for (const f of ["/deployments.json", "/deployments.base-sepolia.json"]) {
    const r = await fetch(f, { cache: "no-store" });
    if (r.ok && (r.headers.get("content-type") ?? "").includes("json")) return (await r.json()) as Deployment;
  }
  throw new Error("No deployment config: run script/devnet.sh (local) or script/frontend-config.sh (testnet).");
}

export function chainOf(d: Deployment): Chain {
  return defineChain({
    id: d.chainId,
    name: d.network,
    nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
    rpcUrls: { default: { http: [d.rpc] } },
  });
}

export function publicClientOf(d: Deployment): PublicClient {
  return createPublicClient({ chain: chainOf(d), transport: http(d.rpc) }) as PublicClient;
}

export function testClientOf(d: Deployment) {
  return createTestClient({ chain: chainOf(d), mode: "anvil", transport: http(d.rpc) });
}

type Eip1193 = { request: (a: unknown) => Promise<unknown> };

/** A wallet the browser announced (EIP-6963): every installed wallet answers with its name, icon and provider. */
export type InjectedWallet = { info: { uuid: string; name: string; icon: string; rdns: string }; provider: Eip1193 };

/** Ask every installed wallet to announce itself. Falls back to window.ethereum for wallets without EIP-6963. */
export async function discoverWallets(): Promise<InjectedWallet[]> {
  const found = new Map<string, InjectedWallet>();
  const on = (e: Event) => {
    const w = (e as CustomEvent<InjectedWallet>).detail;
    if (w?.info?.uuid && w.provider) found.set(w.info.uuid, w);
  };
  window.addEventListener("eip6963:announceProvider", on);
  window.dispatchEvent(new Event("eip6963:requestProvider"));
  await new Promise((r) => setTimeout(r, 400));
  window.removeEventListener("eip6963:announceProvider", on);
  const list = [...found.values()];
  const legacy = (window as unknown as { ethereum?: Eip1193 }).ethereum;
  if (!list.length && legacy) {
    list.push({ info: { uuid: "legacy", name: "Browser wallet", icon: "", rdns: "" }, provider: legacy });
  }
  return list;
}

/** A wallet from one of the local dev accounts. */
export function devWallet(d: Deployment, devName: string): WalletClient {
  return createWalletClient({ account: privateKeyToAccount(d.devAccounts![devName]), chain: chainOf(d), transport: http(d.rpc) });
}

/** Connect the wallet the user picked, and make sure it signs on this deployment's chain (adding it if needed). */
export async function connectWallet(d: Deployment, eth: Eip1193): Promise<WalletClient> {
  const chain = chainOf(d);
  const accounts = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
  if (!accounts?.length) throw new Error("This wallet has no account. Create or import one in it, or pick another wallet.");
  const wallet = createWalletClient({ account: getAddress(accounts[0]), chain, transport: custom(eth) });
  if ((await wallet.getChainId()) !== chain.id) {
    try {
      await wallet.switchChain({ id: chain.id });
    } catch {
      await wallet.addChain({ chain });
      await wallet.switchChain({ id: chain.id });
    }
  }
  return wallet;
}

// ---------------------------------------------------------------- prices

const Q96 = 2 ** 96;

/** TOKEN price in quote units from a pool sqrtPriceX96 (pool price = currency1 per currency0). */
export function tokenPrice(sqrtPriceX96: bigint, tokenIsCurrency0: boolean): number {
  const p = (Number(sqrtPriceX96) / Q96) ** 2;
  return tokenIsCurrency0 ? p : p === 0 ? 0 : 1 / p;
}

/** The pool sqrtPriceX96 for a TOKEN price in quote units (0 → 0, meaning "no minimum"). */
export function sqrtPriceFor(price: number, tokenIsCurrency0: boolean): bigint {
  if (!(price > 0)) return 0n;
  const pool = tokenIsCurrency0 ? price : 1 / price;
  return BigInt(Math.floor(Math.sqrt(pool) * Q96));
}

export function tickPrice(tick: number, tokenIsCurrency0: boolean): number {
  const p = 1.0001 ** tick;
  return tokenIsCurrency0 ? p : 1 / p;
}

export const MIN_SQRT_LIMIT = 4295128740n; // TickMath.MIN_SQRT_PRICE + 1
export const MAX_SQRT_LIMIT = 1461446703485210103287273052203988822378723970341n; // TickMath.MAX_SQRT_PRICE - 1
