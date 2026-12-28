# Warped: English V2 liquidity auction

An English auction escrows PNDC, one round per Pond spawn round. The highest standing bid when the round ends wins a round-pinned fee entitlement. The winning PNDC is released to the on-chain `WarpRouter`, which wraps it into wPOND and sends it through deBridgeGate to a dedicated Solana receiver. No EOA ever holds the PNDC. The receiver can only be rotated by the multisig behind a 7-day public timelock. Losing bidders recover their PNDC. This is a new deployment; the legacy Dutch address is not compatible with this ABI.

The contract deploys paused and is owned by a multisig from construction. The owner's first unpause launches it but opens no round.

### Rounds follow spawn rounds (VERSION 4, owner ruling 2026-12-27)

- The multisig sets a **round keeper** (`setRoundKeeper`): the hub's Ethereum key. It cannot be zero or the owner.
- When a spawn round opens, the keeper calls `openRound()`. The round has no end yet (`expiresAt` = `OPEN_ENDED`). Bids go in and every bidder can exit at any time.
- When the spawn round ends, the keeper calls `closeRound(id)`. The round now ends 5 minutes later (`CLOSING_WINDOW`). Exits lock at once. A bid in the last 2 minutes pushes the end to `now + 2 min`, never past 10 minutes after the closing end.
- After the end, anyone calls `finalize`. The next round waits for the next `openRound`. Rounds never overlap.
- There is no maximum round length. The keeper chooses when a round closes, but it cannot move or hold funds. If the keeper stops, the round stays open and every bid stays withdrawable.

First bids require one trillion PNDC; top-ups are whole billions. Ties favor the bidder who first reached that total. A finalized winner cannot refund the winning stake, except through the grace-period escape below.

### Anti-snipe and escape constants

| Constant | Value | Rule |
| --- | --- | --- |
| `MAX_PARTICIPANTS` | 256 | When full, a new bid must beat the smallest active bid; that bid is evicted to a pull refund (ties evict the latest) |
| `OPEN_ENDED` | `type(uint256).max` | `expiresAt` and `hardCloseAt` of an open round the keeper has not closed |
| `CLOSING_WINDOW` | 5 minutes | `closeRound` sets the end to `now + 5 min` |
| `SOFT_CLOSE_WINDOW` | 2 minutes | A bid with less than 2 min left moves the end to `now + 2 min` (was 15 min with 7-day rounds) |
| `MAX_EXTENSION` | 10 minutes | The end never passes `hardCloseAt = closing end + 10 min` (was 24 h) |
| `EXIT_LOCK_WINDOW` | 5 minutes | No exits in the last 5 minutes, so none in the closing window (was 1 h; always longer than the soft-close window, so an extension never reopens exits) |
| `WARP_GRACE_PERIOD` | 14 days | `sendToWarp` only works before `warpDeadline(id)` = finalize + 14 days + time paused since (pauses block `sendToWarp`); after that only `reclaimWinningBid` (winner, works while paused) |
| `MAX_WARP_PAUSE_CREDIT` | 30 days | Cap on the pause credit, so the winner's escape opens no later than 44 days after finalize |
| Pause clock | — | While paused, `finalize`, `openRound` and `closeRound` are blocked and the clock is frozen (exits judged by the time left at the pause). Unpausing adds the paused time to a closing round's `expiresAt` and `hardCloseAt`; an open round stays `OPEN_ENDED` |
| `PAUSE_SETTLEMENT_DELAY` | 30 days | If a pause lasts this long, `finalize` reopens so escrow can never be frozen by the owner |
| `WarpRouter.RECEIVER_TIMELOCK` | 7 days | A proposed receiver only applies to bridges executed after the timelock |
| `WarpRouter.executionFeeCapBps()` | 0 at deploy | Owner-set cap on the wPOND paid to deBridge claimers. While it is 0, `bridgeWithExecutionFee` is disabled. Raising it takes 7 days, lowering it is immediate, and it can never exceed `MAX_EXECUTION_FEE_BPS` = 50 (0.5 %) |
| `WarpRouter.RECLAIM_DELAY` | 30 days | A lot that reached the router but was never bridged can be returned to the round's winner by anyone |

| Function | Access and effect |
| --- | --- |
| `setRoundKeeper(keeper)` | Owner; sets or rotates the round keeper (not zero, not the owner) |
| `openRound()` | Round keeper, while running, after launch, once the previous round is finalized: opens the next round, open-ended |
| `closeRound(expectedId)` | Round keeper, while running, once per round: the round ends in `CLOSING_WINDOW` |
| `deposit(id, amount, deadline)` | Bidder; binds the intended round and expiry |
| `exit()` / `exitAuction(id)` | Bidder refund while the round is open, before the closing window, or after losing settlement |
| `withdrawRefund()` | Pull the PNDC of bids evicted from a full round (any time, also while paused) |
| `finalize(expectedId)` | Permissionless settlement of a closed round after its end; it does not open the next round |
| `sendToWarp(id)` | Permissionless, within the grace period: exact PNDC transfer to the router + `notifyWarp` |
| `reclaimWinningBid(id)` | Winner only, after the grace period, if never sent; the round can never be funded with fees |
| `router.bridge(id)` | Permissionless, payable `quoteFee()`: PNDC → wPOND → deBridgeGate → Solana receiver; excess ETH refunded; the receiver must claim on Solana |
| `router.bridgeWithExecutionFee(id, feeWpond)` | Same, but pays deBridge claimers `feeWpond` (≤ `maxExecutionFee(id)`, which uses the owner cap) out of the lot so the Solana claim is automatic. Off by default |
| `router.setExecutionFeeCap(bps)` / `cancelExecutionFeeCapProposal()` | Router owner: a raise is timelocked 7 days, a lower value applies at once and drops any pending raise |
| `router.proposeReceiver` / `cancelReceiverProposal` | Router owner (multisig); 7-day timelock, events for the hub to alert on |
| `router.activateReceiver()` / `router.reclaim(id)` | Permissionless: persist a due rotation / return a lot unbridged for 30 days to the winner |
| `depositFee(id, grossAmount)` | Only once the round was sent to warp **and** bridged by the router; splits deposited payout tokens between winner and protocol liabilities |
| `claimFee(id)` / `claimFor(id)` | Winner claim or sponsored claim, always to the recorded winner |
| `claimProtocolFees()` | Claims only the caller's reserved protocol share |
| `scheduleTerms(terms)` | Owner; applies share, protocol recipient and disclosure hash to future rounds (`warpDeposit` must equal the immutable `warpSink`) |
| `setPaused(bool)` | Owner; pauses bidding, settlement and release (refunds, claims and the escape keep working); unpausing gives the paused time back to the live round |
| `recoverSurplus(token, recipient, amount)` | Owner; excludes escrow and both fee liabilities |
| `transferOwnership` / `acceptOwnership` | Two-step owner transfer with a two-day acceptance delay |

Fee funding is cumulative, so winners can claim again when new funding arrives. Funding is only accepted after `router.bridge` succeeded for the round; the only paths that return a winner's PNDC (the auction escape and `router.reclaim`) exist only before bridging, so a winner can never hold both the PNDC and fee rights. The AVS integration currently supports gross, verified protocol funding received during the auction window. Automatic POW/user-mining, swap and LP fee attribution is not implemented; the contract does not manufacture that income. Fee terms and recipients cannot be changed retroactively.

## Warping and liquidity

1. `finalize` settles the round; `sendToWarp(id)` moves exactly the winning PNDC to `WarpRouter` and calls `notifyWarp(id, amount)`. The router checks the caller is the auction and the balance delta.
2. Anyone calls `router.bridge(id)` (primary: the hub holds the receiver key and self-claims on Solana) or, if the owner enabled it, `router.bridgeWithExecutionFee(id, feeWpond)`, with `quoteFee()` ETH (currently 0.001 ETH, deBridge `globalFixedNativeFee`). The router calls `warp(amount)` on the wrapper `0x4E810aD33733BEF360B12eB59C98c1D5D3A225F8` (it must be a solver) and gets `amount / 1e15` wPOND.
3. The router calls deBridgeGate `0x43dE2d77BF8027e25dBD179B491e8d64f38398aA` `send(wPOND, wpondOut, 7565164, abi.encodePacked(receiver), "", false, 0, autoParams)`. `autoParams` is empty for `bridge`, and `abi.encode(SubmissionAutoParamsTo(feeWpond, 0, abi.encodePacked(receiver), ""))` for `bridgeWithExecutionFee`. deBridge keeps a 10 bps transfer fee and then the execution fee, so for a 1T lot with the max fee Solana gets 99.4 % (fork: `Sent.amount` 994,000,000,000,000 of 1e15).
4. The Solana claim moves the wPOND (mint `3JgFwoYV74f6LwWjQWnr3YDPFnmBdwQfNyubv99jqUoq`) to the receiver. On mainnet today, sends with no execution fee were claimed by the receiver wallet itself (it signed and paid the Solana `Claim` tx). An execution fee pays deBridge claimers to do it. See AUDIT.md.
5. Only a finalized positive destination credit becomes a spendable LP lot. The winner receives fee rights, not the wPOND.

PNDC has 18 decimals and wPOND has 3. Auction lots are whole billions of PNDC, so they always divide exactly by `10^15`. The router rejects any lot that does not (`dust amount`), because the wrapper would silently keep the remainder.

## Deployment and validation

`script/DeployEnglishV2.s.sol` deploys the router (with the auction's precomputed address), then the auction with the router as `warpSink` and `AUCTION_OWNER_MULTISIG` as owner. Required env: `AUCTION_OWNER_MULTISIG` (must have code), `AUCTION_FEE_TOKEN`, `AUCTION_WINNER_SHARE_BPS`, `AUCTION_PROTOCOL_FEE_RECIPIENT`, `AUCTION_POLICY_HASH`, `WARP_SOLANA_RECEIVER` (bytes32 of a **dedicated** Solana wallet pubkey, not a token account). The script and the router constructor reject zero and the shared bot wallets `1orFCnFf…WWL` and `AYg4dKoZ…opT`. The multisig also owns the router.

### Anvil mainnet-fork dry run (2026-12-20, fork block 26677053, local anvil on wonder-mbp only)

`forge script script/DeployEnglishV2.s.sol --rpc-url http://127.0.0.1:8547 --broadcast --unlocked --sender 0xf39F…2266`, with a placeholder Safe-code contract `0x…5aFE01` as owner, USDC as fee token and a generated receiver `keccak256("lma-dry-run-dedicated-receiver")`. The same run checked that the shared wallets, zero and a missing `WARP_SOLANA_RECEIVER` all revert:

| Item | Result |
| --- | --- |
| WarpRouter | `0x10d1B4FCb9e1998D965ab00e363D9C4606effC36`, 2,008,231 gas |
| LiquidityMiningAuction | `0xCCE721cFEf504BDa58c3d126E9F4e2F50d2098Dc`, 3,779,991 gas |
| Post-checks | both owners = multisig, `executionFeeCapBps()` = 0, `warpSink` = router, `router.auction()` = auction, `gate()`/`wrapper()`/`pndc()` match, paused, VERSION 3, `quoteFee()` = 0.001 ETH |
| Fork test gas | deposit 253,596 · finalize 287,749 · depositFee 146,404 · full-round eviction deposit 2,150,744 · sendToWarp 223,919 · bridge 306,246 · bridgeWithExecutionFee 348,687 (includes the one-time cap activation) |

Addresses depend on the deployer nonce; the real deployment will differ.

### Full-round gas (256 slots, `test/FullRoundGas.t.sol`)

A round filled to `MAX_PARTICIPANTS` = 256, with the smallest bid in the last slot so the eviction scan reads every slot (the worst case), then finalize over all 256 participants. Unit test (mock tokens, local EVM), VERSION 4, measured 2026-12-27 on wonder-mbp:

| Call | Gas | Asserted ceiling |
| --- | --- | --- |
| Outbidding deposit that evicts the smallest of 256 (open round) | 2,154,923 | < 2,600,000 (the hub's `FULL_ROUND_BID_GAS_LIMIT`) |
| Same, in the closing window with a soft-close extension | 2,161,882 | < 2,600,000 |
| `finalize` with 256 participants | 1,984,953 | < 2,600,000 |

All stay far below the 30M block gas limit. The mainnet-fork figure above (full-round eviction deposit 2,150,744, VERSION 3) agrees.

See [INTEGRATION.md](INTEGRATION.md) for paused deployment and custody cutover, and Pond's `docs/auction-warp-integration.md` for the full admin/API/worker runbook. The UI is `/mining/bid`; admin controls are under `/ez/deepliquidity`.

Run `make test` (`forge test`) for unit, fuzz and invariant tests (the fork tests report as skipped), and `make test-fork` for the live wrapper + deBridgeGate path on a read-only mainnet fork (`FORK_RPC` defaults to `https://ethereum-rpc.publicnode.com`; override with `make test-fork FORK_RPC=...`). `make test-all` runs both. The suite covers escrow/fee solvency, tie ordering, soft close and its cap, the exit lock, the grace escape, the pause clock and paused settlement, bridged-only fee funding, exact token movement, router exactly-once, execution-fee encoding and cap, receiver rotation, fee refunds, reentrancy, delayed ownership, immutable round rights and launch timing. See [AUDIT.md](AUDIT.md) for the threat model and release checklist.

Earlier drafts under `LiquidVault-alpha.sol`, `tests/` and `simulators/` are reference material outside the configured Foundry build.
