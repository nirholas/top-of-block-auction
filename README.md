# TopOfBlockAuction

TopOfBlockAuction is a Uniswap v4 hook that auctions the right to make the first swap in each block of a pool. Searchers bid native currency for a named future block, the highest bid wins that block's first slot, and the winning bid is donated to the pool's liquidity providers. Everyone else can still trade in that block, just not first. Unaudited. No owner and no fee for the hook, but it does hold bids, refunds and proceeds in native currency until they are paid out.

- **Site:** https://top-of-block-auction.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/TopOfBlockAuctionHook.sol`](src/hooks/TopOfBlockAuctionHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| What is sold | The right to make the first swap against the pool in one block. Only the swap is gated. Adding or removing liquidity and donating are never blocked. |
| Auction | `bid(key, blockNumber)` with native currency. The block must be at least `leadBlocks` ahead of the current one. The bid must be at least `minBid` and strictly higher than the standing bid for that block. |
| Winner | The highest bid standing when the block arrives. The first swap in that block must come from the winner, as the hook sees it (the contract that called the `PoolManager`, usually a router). Any other first swap reverts with `SlotBelongsTo`. Once the winner has swapped, or if nobody bid, the block is ordinary. |
| Losing bids | Credited to the outbid bidder at once and taken back with `withdrawRefund()`. Losing costs gas only. |
| Winning bids | Used slot: the bid accrues to the pool's proceeds in that swap. Unused slot: anyone can call `settleUnused` after the block is over and the bid accrues to the proceeds the same way. |
| Paying the providers | `distribute(key)` donates the accrued proceeds to the pool, so they go to whoever has liquidity in range at that moment. Anyone can call it. |
| Callbacks | `afterInitialize`, `beforeSwap` (2 of 14). Mask `0x1080`. |
| Fee | None for the hook. The pool's LP fee is whatever its key says and is not changed. |
| Where the funds sit | In the hook, in native currency: outstanding bids, refunds not yet withdrawn, and proceeds not yet distributed. |
| Pools served | Any number, but only pools whose `currency0` is the native currency (the zero address). A pool of two ERC-20s is rejected when initialized. |
| Admin | None. No owner, no pause, no upgrade path. |

## How it works

The first swap in a block against a pool whose price has moved overnight is worth money, and today that money goes to whoever wins the gas auction or pays the builder. The liquidity providers, whose stale quote is the source of the value, receive the ordinary swap fee and nothing else.

The hook runs the auction inside the pool, per block, with no auctioneer. A searcher bids native currency for a named future block. Bidding at least `leadBlocks` ahead means the winner is already known when the block opens, so `beforeSwap` only has to check who is swapping. A bid for the block being built could not be settled without knowing bids that have not arrived yet.

When a block arrives that has a standing winner and no used slot, `beforeSwap` lets only the winner's swap through, marks the slot used and adds the bid to the pool's proceeds. A pool with no bid for the current block behaves exactly like a pool with no hook. Proceeds are paid out separately by `distribute`, so a swap never pays for somebody else's distribution.

An outbid bid is never taken. It is credited to the bidder and withdrawn with `withdrawRefund()`, which pulls rather than pushes, so a bidder that cannot receive native currency cannot hold up the auction.

## Prior art

The mechanism is the am-AMM auction (Adams, Moallemi, Reynolds, Robinson), which auctions pool management rights over a longer horizon, and the broader family of order-flow auctions run off-chain by builders and relays. Running the auction per block, inside the pool, with the winner known before the block opens so no auctioneer is needed, is the contribution here.

## Where it does not help

- **It does not make the winner first in the block.** It sells the first slot in the pool's own accounting. A builder who controls ordering can place their own transaction ahead of the winner's, and the winner then has a slot that is no longer first. It raises the cost of that rather than preventing it.
- **A winner who never swaps stalls the pool for that block.** Every other swap against the pool in the block reverts with `SlotBelongsTo` until the next block. The stalled bid is forfeited to the providers afterwards with `settleUnused`, so stalling costs at least `minBid`. Set `minBid` high enough that this is not cheap.
- **The winner has to be the contract that calls the `PoolManager`.** The hook compares the winner with the `sender` argument, which is the router, not the account that sent the transaction. A bid placed from an ordinary account cannot be used to swap through a router: the bid must be placed by the router or other contract that will make the swap.
- **Distribution is not time-weighted.** `distribute` donates to the liquidity in range when it runs, so a provider who adds liquidity just before it runs and removes it afterwards takes a share, and it reverts while the pool has no liquidity.

## Using it

The pool's terms arrive out of band, because Uniswap v4 removed `hookData` from `initialize`. Call `configure` for a pool key whose pool does not exist yet, then initialize it. The terms are fixed from then on, but until the pool exists anyone can call `configure` for its key and the last call wins, so do both in one transaction. The constructor takes only the `PoolManager`.

```solidity
// currency0 must be the native currency: Currency.wrap(address(0))
PoolKey memory key = PoolKey(Currency.wrap(address(0)), tokenB, 3000, 60, IHooks(address(hook)));

hook.configure(
    key,
    TopOfBlockAuctionHook.Config({
        leadBlocks: 1,         // bids must target at least 1 block ahead
        minBid: 0.01 ether     // wei of native currency
    })
);
poolManager.initialize(key, startingSqrtPriceX96);

// A searcher contract (the one that will call the PoolManager) bids for a future block:
hook.bid{value: 0.5 ether}(key, block.number + 1);

// Anyone can pay out what has accrued, once the pool has liquidity:
hook.distribute(key);
```

### Parameters

| Parameter | Type | Units and limits |
| --- | --- | --- |
| `leadBlocks` | `uint32` | Blocks. At least 1, else `InvalidLead()`. A bid for block `n` is accepted only if `n >= block.number + leadBlocks`. |
| `minBid` | `uint128` | Wei of native currency. A bid below it reverts with `BidTooLow(minBid)`. A bid must also be strictly higher than the standing one, so 0 means "any nonzero bid". |

### Functions

| Function | Who | What it does |
| --- | --- | --- |
| `bid(key, blockNumber)` payable | anyone | Bids for the first slot in `blockNumber`. Credits the outbid bidder. |
| `withdrawRefund()` | an outbid bidder | Pays out the caller's refund balance. |
| `settleUnused(key, blockNumber)` | anyone | After the block is over, moves a winning bid whose slot was never used into the proceeds. |
| `distribute(key)` | anyone | Donates the accrued proceeds to the pool. |
| `winnerOf`, `slotTaken`, `refunds`, `proceeds`, `configOf`, `earliestBiddableBlock` | view | Auction state. |

## What it reverts with

| Error | Meaning |
| --- | --- |
| `BidTooLow(uint256)` | The bid does not beat the standing one, or is below `minBid`. |
| `BlockTooSoon(uint256)` | The bid targets a block that is not far enough ahead, or has already passed. |
| `BlockNotOver()` | `settleUnused` was called for a block that has not passed yet. |
| `InvalidLead()` | `leadBlocks` of zero would ask the pool to settle an auction inside the block it is bidding on. |
| `NativeCurrencyRequired()` | The pool's `currency0` is not the native currency. The `PoolManager` wraps this when it rejects the pool. |
| `NoUnusedBid()` | Nobody holds an unused winning bid for that block. |
| `NothingToWithdraw()` | There is nothing to withdraw or distribute. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |
| `PoolNotInitialized()` | `bid` was called for a pool that does not exist, where nobody could swap or receive the bid. |
| `SlotBelongsTo(address)` | Somebody else holds the first slot in this block. The `PoolManager` wraps this when it rejects the swap. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 2 of the fourteen:

- `afterInitialize`
- `beforeSwap`

Mask: `0x1080`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # TopOfBlockAuction
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # mev, auction, order-flow, lp-economics, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/top-of-block-auction
cd top-of-block-auction
forge build
forge test
```

The tests here ran on Foundry 1.10.1 with Solidity 0.8.26 and EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Built on OpenZeppelin's `BaseHook` and tested against a real `PoolManager` (24 Foundry tests, two files). No third party has reviewed it, and `hook.json` lists no deployments. Read "where it does not help" above before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is TopOfBlockAuction?

A Uniswap v4 hook that sells the first swap in each block of a pool to the highest bidder and donates the winning bid to the pool's liquidity providers. See [`src/hooks/TopOfBlockAuctionHook.sol`](src/hooks/TopOfBlockAuctionHook.sol).

### How do I bid for a block?

Call `bid(key, blockNumber)` with native currency. `blockNumber` must be at least `leadBlocks` ahead of the current block, the value must be at least `minBid`, and it must be strictly higher than the standing bid for that block. The hook compares the winner with the `sender` it sees in `beforeSwap`, which is the contract that calls the `PoolManager`, so the bid has to come from the router or searcher contract that will make the swap.

### What happens to a bid that loses?

It is credited to you the moment someone outbids you and you take it back with `withdrawRefund()`. Nothing is taken from a losing bidder.

### Where does the winning bid go?

When the winner swaps, the bid is added to the pool's proceeds. Anyone then calls `distribute(key)`, which donates the proceeds to the pool through the `PoolManager`. The providers with liquidity in range at that moment share it by liquidity. If the pool has no liquidity the call reverts and the proceeds stay accrued.

### What if the winner never trades in their block?

Every other swap against the pool in that block reverts with `SlotBelongsTo`. After the block is over anyone can call `settleUnused(key, blockNumber)`, which moves the bid into the proceeds, so the providers still receive it. Stalling a pool for a block therefore costs the staller at least `minBid`.

### Does it work with an ERC-20 pair?

No. Bids and proceeds are native currency and proceeds are donated into `currency0`, so the pool's `currency0` must be the native currency. The hook rejects any other pool when it is initialized.

### Does the winner always trade first in the block?

Not necessarily. The hook sells the first slot in the pool's own accounting, so a builder who controls transaction ordering can place a transaction before the winner's. It raises the cost of doing that, it does not prevent it. "A block" is also whatever `block.number` counts on the chain you deploy to.

### Who controls it?

Nobody. There is no owner, no pause and no upgrade path. Pool terms are set with `configure` before the pool exists, and anyone can call it until then, so configure and initialize in one transaction.

### Is it audited or deployed?

It is unaudited, and `hook.json` records no deployments. `script/Deploy.s.sol` mines a CREATE2 salt for the `0x1080` address mask and deploys it. The constructor takes only the `PoolManager`.

### How do I run the tests?

```bash
git clone --recurse-submodules https://github.com/nirholas/top-of-block-auction
cd top-of-block-auction
forge test
```

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/top-of-block-auction/issues) or [start a discussion](https://github.com/nirholas/top-of-block-auction/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
