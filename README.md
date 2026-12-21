# Warped: English V2 liquidity auction

A recurring seven-day English auction escrows PNDC. The highest standing bid at expiry wins a round-pinned fee entitlement. The winning PNDC is released to the immutable on-chain `WarpRouter`, which wraps it into wPOND and sends it through deBridgeGate to a pinned Solana receiver. No EOA ever holds the PNDC. Losing bidders recover their PNDC. This is a new deployment; the legacy Dutch address is not compatible with this ABI.

The contract deploys paused and is owned by a multisig from construction. The owner's first launch starts a full seven-day window. First bids require one trillion PNDC; top-ups are whole billions. Ties favor the bidder who first reached that total. A finalized winner cannot refund the winning stake, except through the grace-period escape below.

### Anti-snipe and escape constants

| Constant | Value | Rule |
| --- | --- | --- |
| `SOFT_CLOSE_WINDOW` | 15 minutes | A bid with less than 15 min left moves the end to `now + 15 min` |
| `MAX_EXTENSION` | 24 hours | The end never passes `hardCloseAt = scheduled end + 24 h` |
| `EXIT_LOCK_WINDOW` | 1 hour | No exits in the last hour (always longer than the soft-close window, so an extension never reopens exits) |
| `WARP_GRACE_PERIOD` | 14 days | `sendToWarp` only works for 14 days after finalize; after that only `reclaimWinningBid` (winner, works while paused) |
| `WarpRouter.RECLAIM_DELAY` | 30 days | A lot that reached the router but was never bridged can be returned to the round's winner by anyone |

| Function | Access and effect |
| --- | --- |
| `deposit(id, amount, deadline)` | Bidder; binds the intended round and expiry |
| `exit()` / `exitAuction(id)` | Bidder refund before expiry or after losing settlement |
| `finalize(expectedId)` | Permissionless settlement of a launched expired round |
| `sendToWarp(id)` | Permissionless, within the grace period: exact PNDC transfer to the router + `notifyWarp` |
| `reclaimWinningBid(id)` | Winner only, after the grace period, if never sent; blocks further fee funding |
| `router.bridge(id)` | Permissionless, payable `quoteFee()`: PNDC → wPOND → deBridgeGate → Solana receiver; excess ETH refunded |
| `depositFee(id, grossAmount)` | Splits deposited payout tokens between winner and protocol liabilities |
| `claimFee(id)` / `claimFor(id)` | Winner claim or sponsored claim, always to the recorded winner |
| `claimProtocolFees()` | Claims only the caller's reserved protocol share |
| `scheduleTerms(terms)` | Owner; applies share, protocol recipient and disclosure hash to future rounds (`warpDeposit` must equal the immutable `warpSink`) |
| `setPaused(bool)` | Owner; pauses new bidding and release, preserving refunds and claims |
| `recoverSurplus(token, recipient, amount)` | Owner; excludes escrow and both fee liabilities |
| `transferOwnership` / `acceptOwnership` | Two-step owner transfer with a two-day acceptance delay |

Fee funding is cumulative, so winners can claim again when new funding arrives. The AVS integration currently supports gross, verified protocol funding received during the auction window. Automatic POW/user-mining, swap and LP fee attribution is not implemented; the contract does not manufacture that income. Fee terms and recipients cannot be changed retroactively.

## Warping and liquidity

1. `finalize` settles the round; `sendToWarp(id)` moves exactly the winning PNDC to `WarpRouter` and calls `notifyWarp(id, amount)`. The router checks the caller is the auction and the balance delta.
2. Anyone calls `router.bridge(id)` with `quoteFee()` ETH (currently 0.001 ETH, deBridge `globalFixedNativeFee`). The router calls `warp(amount)` on the wrapper `0x4E810aD33733BEF360B12eB59C98c1D5D3A225F8` (it must be a solver) and gets `amount / 1e15` wPOND.
3. The router calls deBridgeGate `0x43dE2d77BF8027e25dBD179B491e8d64f38398aA` `send(wPOND, wpondOut, 7565164, abi.encodePacked(solanaReceiver), "", false, 0, "")`. deBridge keeps a 10 bps transfer fee from the amount, so Solana gets 99.9 %.
4. The Solana side must be claimed before the wPOND (mint `3JgFwoYV74f6LwWjQWnr3YDPFnmBdwQfNyubv99jqUoq`) reaches the receiver. See AUDIT.md: the claim flow for a plain send to Solana is not verified yet.
5. Only a finalized positive destination credit becomes a spendable LP lot. The winner receives fee rights, not the wPOND.

PNDC has 18 decimals and wPOND has 3. Auction lots are whole billions of PNDC, so they always divide exactly by `10^15`. The router rejects any lot that does not (`dust amount`), because the wrapper would silently keep the remainder.

## Deployment and validation

`script/DeployEnglishV2.s.sol` deploys the router (with the auction's precomputed address), then the auction with the router as `warpSink` and `AUCTION_OWNER_MULTISIG` as owner. Required env: `AUCTION_OWNER_MULTISIG` (must have code), `AUCTION_FEE_TOKEN`, `AUCTION_WINNER_SHARE_BPS`, `AUCTION_PROTOCOL_FEE_RECIPIENT`, `AUCTION_POLICY_HASH`, `WARP_SOLANA_RECEIVER` (bytes32 pubkey; Gigaswap `1orFCnFf…WWL` = `0x0034f8ee821a0386910574a3eb1c3b62ba1104436af6ab472749c72aa8b1cf51`).

### Anvil mainnet-fork dry run (2026-12-20, block 26675595, local anvil only)

`forge script script/DeployEnglishV2.s.sol --rpc-url http://127.0.0.1:8547 --broadcast --unlocked --sender 0xf39F…2266`, with a placeholder Safe-code contract `0x…5aFE01` as owner and USDC as fee token:

| Item | Result |
| --- | --- |
| WarpRouter | `0x10d1B4FCb9e1998D965ab00e363D9C4606effC36`, 1,301,389 gas |
| LiquidityMiningAuction | `0xCCE721cFEf504BDa58c3d126E9F4e2F50d2098Dc`, 3,356,161 gas |
| Post-checks | owner = multisig, `warpSink` = router, `router.auction()` = auction, paused, `quoteFee()` = 0.001 ETH |
| Fork test gas | deposit 253,573 · finalize 282,932 · sendToWarp 218,976 · bridge 300,505 |

Addresses depend on the deployer nonce; the real deployment will differ.

See [INTEGRATION.md](INTEGRATION.md) for paused deployment and custody cutover, and Pond's `docs/auction-warp-integration.md` for the full admin/API/worker runbook. The UI is `/mining/bid`; admin controls are under `/ez/deepliquidity`.

Run `forge test` for unit, fuzz and invariant tests (the fork test is reported as skipped), and `forge test --match-contract WarpRouterForkTest --fork-url $ETH_RPC_URL` for the live wrapper + deBridgeGate path. The suite covers escrow/fee solvency, tie ordering, soft close and its cap, the exit lock, the grace escape, exact token movement, router exactly-once, fee refunds, reentrancy, delayed ownership, immutable round rights and launch timing. See [AUDIT.md](AUDIT.md) for the threat model and release checklist.

Earlier drafts under `LiquidVault-alpha.sol`, `tests/` and `simulators/` are reference material outside the configured Foundry build.
