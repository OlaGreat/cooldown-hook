# Cooldown

A Uniswap v4 hook that lets insider token unlocks (team, investor and treasury tokens) be sold **only into incoming buys**, under a public plan committed in advance. The idea borrows from the US Rule 144 volume limits and Rule 10b5-1 trading plans.

Unlocked tokens can't be dumped into the pool. Instead, the hook fills part of each buy from the insider's inventory, never below the recent average (TWAP) price, and within a published volume cap.

Built for the UHI11 Uniswap Hookathon (Atrium).

> **Status: work in progress.** The current hook is a skeleton. It declares the final hook permissions and tells buys from sells, but doesn't fill orders yet.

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

- [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks) (MIT): `BaseHook`, used in `src/CooldownHook.sol`
- [Uniswap v4-core](https://github.com/Uniswap/v4-core): test utilities (`Deployers`), used in `test/CooldownHook.t.sol`
- [forge-std](https://github.com/foundry-rs/forge-std)
