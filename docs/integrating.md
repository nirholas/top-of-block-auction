# Integrating TopOfBlockAuction

## From Solidity

```solidity
import {TopOfBlockAuctionHook} from "top-of-block-auction/src/hooks/TopOfBlockAuctionHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

PoolKey memory key = PoolKey({
    currency0: Currency.wrap(address(0)),  // must be the native currency
    currency1: tokenB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

hook.configure(
    key,
    TopOfBlockAuctionHook.Config({
        leadBlocks: 1,       // bids must target at least this many blocks ahead
        minBid: 0.01 ether   // wei of native currency
    })
);
poolManager.initialize(key, startingSqrtPriceX96);

// The contract that will call the PoolManager (a router or searcher contract) bids:
hook.bid{value: 0.5 ether}(key, block.number + 1);

// After the block, if the winner never swapped, and then whenever the pool has liquidity:
hook.settleUnused(key, blockNumber);
hook.distribute(key);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("top-of-block-auction");
const address = hookAddress("top-of-block-auction", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "TopOfBlockAuction"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **Only native-currency pools.** `currency0` must be the zero address. A pool of two ERC-20s is rejected when it is initialized, because proceeds are native currency and are donated into `currency0`.
- **The winner is the contract that calls the `PoolManager`.** The hook checks the `sender` it is given, which is the router, not the account behind it. Place the bid from the contract that will swap, or the swap reverts with `SlotBelongsTo`. A router that wraps the swap in its own contract needs that contract to be the bidder.
- **A winner who does not swap stalls the pool for that block.** Every other swap in the block reverts with `SlotBelongsTo`. Call `settleUnused` after the block to forfeit the bid to the providers, and set `minBid` high enough that stalling is not cheap.
- **`distribute` pays whoever has liquidity in range when it runs**, and reverts while there is none, leaving the proceeds accrued.
- **Configure before you initialize.** The parameters are fixed for the pool's lifetime, and a pool the hook was never configured for cannot be created at all.
- **Anyone can configure a key that has no pool yet.** If someone front-runs your configuration with terms you did not want, pick a different `tickSpacing` and configure that instead. It is a different pool id and it costs them their gas.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://top-of-block-auction.pages.dev.
