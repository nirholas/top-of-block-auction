# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

TopOfBlockAuction is a Uniswap v4 hook that auctions the first swap in each block of a pool: the highest bid in native currency wins the slot and is donated to the pool's liquidity providers. No owner. Unaudited.

- Homepage: https://top-of-block-auction.pages.dev
- Source: https://github.com/nirholas/top-of-block-auction
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/TopOfBlockAuctionHook.sol`: the hook. Extends OpenZeppelin's `BaseHook` (via `uniswap-hooks`), `src/base/ForgeMetadata.sol` (on-chain identity) and `src/base/PoolConfigurable.sol` (per-pool terms set before the pool exists), and implements `IUnlockCallback` to donate proceeds to the pool.
- `src/interfaces/IHookMetadata.sol`: the on-chain identity interface. `src/libraries/Chains.sol`: PoolManager addresses by chain id.
- `test/TopOfBlockAuctionHook.t.sol` (12 tests, one fuzzed) and `test/TopOfBlockAuctionBehaviour.t.sol` (12 tests pinning where proceeds go, what happens to an unused bid, how a winner can stall a block, and what can change before a pool exists). `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol`: mines the CREATE2 salt and deploys. The constructor takes only the `PoolManager`, so it needs only `PRIVATE_KEY`.
- `hook.json`: the manifest `specURI()` points at, including the ABI. `web/`: the static site (`web/src/`, `node web/build.mjs` writes the gitignored `web/dist/`). `docs/`: deploying and integrating notes.
- `lib/`: git submodules (`git clone --recurse-submodules`). Do not edit them.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/top-of-block-auction
cd top-of-block-auction
```

There is no npm install step. `package.json` only has script wrappers.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (tests here ran on Foundry 1.10.1, Solidity 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |
| dry-run deploy | `forge script script/Deploy.s.sol --rpc-url $RPC_URL` |

## Rules specific to this repo

- The hook's flags are `afterInitialize | beforeSwap` (mask `0x1080`). Tests, the deploy script and the README must agree.
- The hook holds native currency (bids, refunds, proceeds). Every wei it holds must be accounted for by `winnerOf`, `refunds` or `proceeds`. Do not add a path that sends it to a caller-chosen address: `distribute` donates to the pool on purpose.
- Pools must have the native currency as `currency0`, because proceeds are donated into it. `afterInitialize` rejects anything else.
- If you regenerate `hook.json`'s ABI after changing the contract, keep its `errors`, `limitation` and `description` in step with the NatSpec.
- If the constructor ever gains arguments, `script/Deploy.s.sol` must pass them too, with a test in `test/DeployScript.t.sol` that proves it.
- Never write "deployed" or "production": `hook.json` lists no deployments and the hook is unaudited.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/top-of-block-auction/issues
- Questions and ideas: https://github.com/nirholas/top-of-block-auction/discussions
- Security issues: report privately at https://github.com/nirholas/top-of-block-auction/security/advisories/new, never in a public issue.
