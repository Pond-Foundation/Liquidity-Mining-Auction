# Audit notes: LiquidityMiningAuction V4 + WarpRouter

Internal review notes, not an independent audit. An external review is still a release requirement.

## Scope

| File | Role |
| --- | --- |
| `contracts/LiquidityMiningAuction.sol` | English auction for PNDC, one round per Pond spawn round (opened and closed by a round keeper), with soft close, exit lock, fee vaults and the grace-period escape |
| `contracts/WarpRouter.sol` | Custody: PNDC → wPOND (wrapper `warp`) → deBridgeGate `send` to the Solana receiver. Only receiver rotation and the claimer-fee cap are privileged, and both raises are behind a 7-day timelock |
| `script/DeployEnglishV2.s.sol` | Deploys the router and then the auction, with a multisig owner from construction |

Out of scope: the wPOND wrapper `0x4E81…25F8`, deBridgeGate `0x43dE…98aA` and its Solana program, the AVS hub, and the Solana-side PoolVault. Mocks in `contracts/mocks/` are for tests only.

## Money flow

```
keeper --openRound (spawn round opens)--> round open, no end; bids and exits any time
keeper --closeRound (spawn round ends)--> ends in 5 min (+2 min per late bid, cap +10 min); exits locked
bidder --deposit--> Auction (escrow)
                      | finalize (anyone, after the end): highest bid wins (earliest total breaks ties)
                      |-- losers: exitAuction --> bidder
                      |-- before warpDeadline (14 d + paused time, ≤ 44 d): sendToWarp --> WarpRouter.notifyWarp (pending[id])
                      |      anyone: bridge / bridgeWithExecutionFee{fee} --> wrapper.warp --> deBridgeGate.send --> Solana receiver
                      |      30 d unbridged: router.reclaim --> recorded winner
                      `-- from warpDeadline, if never sent: reclaimWinningBid --> winner
```

## Threat model

| Actor | Can | Cannot |
| --- | --- | --- |
| Bidder | Bid, top up, exit at any time while the round is open | Exit once the round is closing, pull a winning stake, re-enter |
| Slot squatter | Fill all 256 slots with refundable 1T minimum bids | Lock real bidders out. When the round is full, a newcomer whose bid beats the smallest active bid takes its slot, and the evicted bid is credited to a pull refund (`withdrawRefund`). Squatting therefore costs real escrow and is undone by any higher bid |
| Sniper | Bid in the final minutes | End a round with a last-second bid: every late bid buys rivals 2 more minutes, up to 10 minutes past the closing end |
| Round keeper (hub Ethereum key) | Open the next round once the last is finalized, and close the open round (once). So it chooses when a round ends, and could end it early while a favored bidder leads | Touch escrow, fees or terms, pick the winner, pause, reopen or extend a closing round, or open overlapping rounds. If it stops, the round stays open and every bid stays withdrawable. The owner rotates it with `setRoundKeeper` |
| Anyone | `finalize`, `sendToWarp`, `bridge`, `bridgeWithExecutionFee`, `activateReceiver`, router `reclaim`, `claimFor` | Pick a recipient: every path pays a fixed address (winner, router, current receiver). The one discretionary input is the execution fee. It is disabled (cap 0) unless the owner enabled it, and never exceeds the active cap (≤ 0.5 %) |
| Auction owner (multisig) | Pause bids, `finalize`, `openRound`, `closeRound` and `sendToWarp` (the paused time is given back to a closing round), schedule future share/recipient/policy, set or rotate the round keeper, recover true surplus | Change the warp sink, touch escrow or fee liabilities, change open-round terms, block refunds, claims or the escape, or block settlement for more than 30 days |
| Router owner (same multisig) | Propose a new Solana receiver (applies only to bridges after a 7-day timelock, events emitted) and cancel a proposal before it is due. Raise `executionFeeCapBps` (7-day timelock, `ExecutionFeeCapProposed`), lower it immediately, or cancel a pending raise | Touch PNDC/wPOND, change the auction, gate, wrapper or deBridge fees, rotate instantly, rotate to zero or a shared wallet, redirect a lot that is already bridged, raise the fee cap instantly or above 50 bps |
| Wrapper owner EOA `0xc687…d78E` | Grant or revoke solver, so it can block bridging | Take PNDC held by the router (revoking solver leads to the 30-day `reclaim`) |
| deBridge | Delay or censor claims; change fees within its own governance | — (trusted for delivery, see below) |

## Invariants (tested)

1. Auction PNDC balance == `totalEscrowed` (invariant `invariant_solvency`, and the fuzz test for send vs reclaim).
2. Every live position is ≥ 1T PNDC (`invariant_minBidFloor`).
3. `expiresAt` never decreases and never exceeds `hardCloseAt` (`testFuzz_softCloseNeverExceedsCapOrShortens`).
4. Exits are open while a round is open and impossible from `closeRound` until settlement: `CLOSING_WINDOW` (5 min) equals `EXIT_LOCK_WINDOW`, and an extension can never reopen exits, because `EXIT_LOCK_WINDOW > SOFT_CLOSE_WINDOW` (`testFuzz_exitLockBoundary`, `test_closeRound_setsWindowAndLocksExitsAtOnce`).
4a. Rounds follow spawn rounds: only the keeper opens and closes, rounds never overlap, an open round can never be finalized, never moves while open (bids and pauses leave it `OPEN_ENDED`), and keeps every bid withdrawable however long it stays open (`test/SpawnRounds.t.sol`, `testFuzz_pauseNeverMovesOpenRound`, `test_longPauseOfOpenRoundKeepsExitsOpen`).
5. For a finalized round, at most one of `sendToWarp` or `reclaimWinningBid` succeeds, and `warpDeadline(id)` splits them. The deadline is `finalizedAt + 14 d` plus the time paused since finalize, capped at `MAX_WARP_PAUSE_CREDIT` = 30 d. A pause can no longer burn the warp window (`sendToWarp` is blocked while paused), and the owner can never delay the winner's escape past `finalizedAt + 44 d`, even with repeated pauses (`test_poc_longPauseNoLongerForcesReclaim`, `test_repeatedPausesShareOneCap`, `testFuzz_pauseScheduleKeepsBoundedEscape`, `testFuzz_sendAndReclaimMutuallyExclusive`, `WarpGraceInvariantTest`).
6. Router: each `auctionId` is notified once and bridged or reclaimed once. A bridge executed before a rotation's activation time always uses the old receiver (`test_rotationTimelockAndEvents`). PNDC balance ≥ `totalPending`. Only the auction can notify, and only for PNDC already received. `bridge` leaves no PNDC, wPOND or ETH behind, and the caller pays exactly `quoteFee()`.
7. 18→3 decimals: lots must be multiples of 1e15 (always true for whole-billion bids) or `notifyWarp` reverts. `wpondOut == pndcIn / 1e15` is checked after `warp`.
8. Fees can only be funded for a round that was sent to warp and bridged (`router.bridged(id) != 0`). Both PNDC-return paths (`reclaimWinningBid` and `router.reclaim`) exist only before bridging, so no round ever has both a returned stake and funded fees (`test_depositFeeRequiresSentAndBridged`, `test_feeFundingFollowsRealRouterState`, `test_winnerReclaimsAfterGraceEvenWhilePaused`).
9. Pausing never costs bidders time. `finalize` is blocked while paused, exits are judged by the time left at the pause, and after unpause the live round keeps exactly that remaining time (`test_poc_finalizeBlockedDuringPauseThenEndMoves`, `testFuzz_pauseNeverShortensOrReopensExpired`, `test_pausedExitUsesFrozenClock`). The only exception is a pause of 30+ days, after which settlement of a closed round reopens (`test_longPauseReopensSettlement_nextRoundWaitsForUnpause`). An open round needs no such reopening: its bids can exit while paused.
10. Slots and refunds: the live round never exceeds `MAX_PARTICIPANTS`. A full round only admits a newcomer who strictly beats the smallest active bid. On a tie, the latest of the smallest bids is evicted, which is the one that loses ties at settlement, so the leader is never evicted. Escrowed positions plus `refunds` always equal `totalEscrowed` and the PNDC balance (`EvictionInvariantTest`, `testFuzz_evictionConservesEscrow`, `test_poc_slotSquattingCannotLockOutRealBidders`).

## Wrapper behaviour, verified on a mainnet fork (2026-12-20)

- `0x4c68aafd(address,bool)` is owner-only (`Ownable: caller is not the owner`) and sets `solver(addr)`, so it is `setSolver`.
- `warp(uint256)` (`0xe5d6bf02`) is solver-only. It pulls the full amount with `transferFrom` and mints `floor(amount / 1e15)`. The remainder is not refunded, which is why the router rejects dust.
- `0x204ab13f(uint256)` burns N raw wPOND and returns **N raw PNDC**, with no ×1e15 scaling (a 1000-unit call returned 1000 wei PNDC). Treat it as unsafe; the router never calls it. Report this to the wrapper owner.
- `owner()` = `0xc687f96D50f70E20bd2C038901BF13a6c5E6d78E` (an EOA), and the owner is itself a solver.

## deBridgeGate parameters (v4.2.1, read on-chain)

- `send(address token, uint256 amount, uint256 chainIdTo, bytes receiver, bytes permitEnvelope, bool useAssetFee, uint32 referralCode, bytes autoParams) payable returns (bytes32 submissionId)`
- The router calls `send(wPOND, wpondOut, 7565164, abi.encodePacked(receiver), "", false, 0, autoParams)` with `value = quoteFee()`.
- `autoParams` is empty for `bridge(id)`. For `bridgeWithExecutionFee(id, fee)` it is `abi.encode(SubmissionAutoParamsTo{executionFee: fee, flags: 0, fallbackAddress: abi.encodePacked(receiver) /* 32 bytes */, data: ""})`, the struct encoding the gate decodes (leading 0x20 tuple offset).
- Evidence for that encoding: real Ethereum→Solana ERC-20 sends in the last ~60k blocks use exactly this shape: flags 0 or 1, `fallbackAddress` = the 32-byte receiver, empty data. Those sends were delivered (deBridge API `isExecuted: true` with a Solana claim tx). The fork test asserts the live gate accepts ours and emits it verbatim in `Sent.autoParams`. The gate takes the execution fee out of the amount after the 10 bps transfer fee (1T lot at max fee: `Sent.amount` = 994e12, `transferFee` = 1e12).
- Receiver: in those sends, every receiver checked on Solana RPC was a system-owned wallet account, not a token account. So `solanaReceiver` must be a wallet pubkey.
- `quoteFee()` = `getChainToConfig(7565164).fixedNativeFee`, or `globalFixedNativeFee` (currently 0.001 ETH; the Solana chain fee is 0) if that is zero, minus the `feeDiscount(router)` bps. Solana `isSupported = true`.
- Transfer fee: `globalTransferFeeBps = 10`, deducted from the wPOND amount, so the Solana credit is 99.9 % of `wpondOut`. The `Bridged.wpondOut` field is the amount sent, before this fee.
- The gate already holds about 27.8T wPOND (`getDebridge(keccak(1, wPOND)).balance` matches). wPOND is native on Ethereum and deBridge-minted on Solana (`3JgF…qUoq`).

## Trust assumptions

1. **Wrapper owner EOA.** A single key can revoke solver and halt bridging, change wrapper behaviour if upgradeable (no proxy was detected), or misuse `0x204ab13f`. Mitigation: the 30-day router `reclaim` to the winner. PNDC never sits with that key.
2. **deBridge.** Validators must sign the submission and someone must claim it on Solana.
   - Observed on mainnet: for three recent sends with executionFee 0, the Solana `Claim` tx was signed and paid by the receiver wallet itself (it was not automatic).
   - `bridgeWithExecutionFee` pays claimers in wPOND, out of the lot, to claim automatically. deBridge describes claimers as executing when the fee covers their cost. **Not observed:** a Solana-bound send with executionFee > 0 being auto-claimed (none in the scanned window), and the fee level claimers need for a fresh wPOND ATA.
   - Fallback: the receiver wallet can always claim manually, and the execution fee then goes to it.
3. **Receiver key (trust change).** The receiver is a Solana hot key. It is no longer immutable: the multisig can rotate it, but only through `proposeReceiver`, which applies 7 days later, emits `ReceiverProposed`, and can be cancelled before it is due. Bridges executed before activation use the old receiver. Zero and the shared bot wallets `1orFC…WWL` and `AYg4d…opT` are rejected by the constructor, `proposeReceiver` and the deploy script. Risk accepted: a compromised multisig can redirect *future* bridges after 7 days of public notice. The hub must alert on `ReceiverProposed`, and the auction owner can pause `sendToWarp` meanwhile.
4. **Execution-fee leakage, closed by default.** `bridgeWithExecutionFee` is permissionless, so with a non-zero cap a front-runner could choose the max fee and claim on Solana itself, taking up to that cap.
   - `executionFeeCapBps` starts at 0, so the fee path is unusable at deploy and the primary path is `bridge(id)` plus a self-claim with the receiver key the hub holds.
   - Only the multisig can raise the cap. A raise waits 7 days and emits `ExecutionFeeCapProposed`, so the hub can alert. Lowering (to 0 included) is immediate and drops any pending raise. The hard ceiling is 50 bps.
   - With the cap at 0, the worst case is that the receiver must claim, which is the expected flow anyway.
5. **Fee token.** It must be a plain ERC-20 without fee-on-transfer (exact-transfer checks revert otherwise).
6. **Auction owner multisig.** It can pause, which delays settlement and `sendToWarp`. It also sets the round keeper.
7. **Round keeper (VERSION 4, owner ruling 2026-12-27).** A hub hot key opens a round when a spawn round opens and closes it when the spawn round ends. There is no maximum round length and the contract cannot see Solana spawn state, so bidders trust the keeper to close on time. It could close a round early while a favored bidder leads, or never close it. It can never move funds: if it stops, bids stay withdrawable. The hub should alert on `RoundClosing` that does not match a spawn round end, and the multisig can rotate the keeper at once. Bidding time and warp-window time are given back on unpause, and settlement reopens after a 30-day pause. The winner can exit 14 days after settlement plus paused time, and never later than 44 days after settlement.

## Residual risks and notes

- A winner whose stake is never sent by `warpDeadline(id)` (14 days plus credited pause, at most 44) gets the PNDC back. Such a round can never have been funded, because funding requires a bridged lot, so there are no fees to refund or forfeit.
- Soft close can stretch a closing round by up to 10 minutes. The next round opens only when the keeper calls `openRound` after finalize, so a spawn round that opens before the previous auction round is finalized has to wait for it.
- If a round's PNDC is reclaimed from the router after 30 days, the auction still shows `sentToWarp = true`. Indexers should read `router.reclaimed(id)`. The auction never accepted fees for that round, since it was never bridged.
- The pause clock extends the round by the paused time even if the round would have ended during the pause; a round that had already expired before the pause stays expired.
- After a 30-day pause, anyone may finalize a closed round mid-pause. That round gets no clock credit. The next round cannot open until the contract is unpaused.
- Fee funding depends on the router's `bridged(id)`, which is set only after deBridgeGate accepted the send. It does not prove Solana delivery, so the hub should still confirm the Solana credit before funding.
- The router owner is immutable (no ownership transfer). If the multisig is lost, the current receiver keeps working but can never be rotated.
- `finalize` iterates over at most 256 participants (well under 5M gas, tested). A new bid into a full round does one bounded pass over the same 256 entries to find the smallest bid: about 2.15M gas measured, asserted below 2.5M. Top-ups and bids into a non-full round do not scan.
- Eviction is not an exit. The evicted bidder (always the smallest) gets a pull refund at any time, even during the exit lock or a pause. Exit-lock and soft-close rules for active bids are unchanged: a late eviction bid extends the round like any other late bid, and the newcomer is exit-locked like everyone else.
- Evicted bidders may re-enter with a higher bid. A bidder can be both an active bidder and owed a refund; the two balances are separate.

## Release checklist

- [ ] Independent audit of both contracts; resolve all findings.
- [ ] Create a **dedicated** Solana receiver wallet (not the shared `1orFC…` or `AYg4d…` bot wallets) and confirm its bytes32 from two sources.
- [ ] Do one small real wPOND send with `bridge(id)` and self-claim it on Solana with the receiver key (fee 0, matching the observed mainnet pattern). Optional: test whether claimers pick up an execution-fee send before ever raising the cap.
- [ ] Hub: alert on `ReceiverProposed` / `ReceiverRotated` / `ExecutionFeeCapProposed`. Bridge with `bridge(id)` and self-claim on Solana with the receiver key. Confirm `executionFeeCapBps() == 0` after deploy, and only raise it if self-claim proves unworkable.
- [ ] `make test-all` green on the release commit.
- [ ] Deploy the multisig first. Run `DeployEnglishV2` as a simulation, then broadcast with a hardware wallet or keystore. Record the receipts.
- [ ] Verify both contracts' sources on Etherscan (same solc 0.8.26, optimizer 200).
- [ ] Wrapper owner calls `0x4c68aafd(router, true)`, then confirm `solver(router) == true`.
- [ ] Confirm `auction.owner() == router.owner() == multisig`, `auction.warpSink() == router`, `router.auction() == auction`, `router.gate()`, `router.wrapper()`, `router.pndc()`, `router.solanaReceiver()`, no pending receiver, and that the auction is paused.
- [ ] Register addresses, creation blocks and the ABI in Pond/AVS; the hub calls `sendToWarp` and then `bridge{value: quoteFee()}` well before `warpDeadline(id)`.
- [ ] Multisig calls `setRoundKeeper(<hub Ethereum keeper address>)`, then confirm `roundKeeper()`.
- [ ] Multisig calls `setPaused(false)` to launch. No round is open yet.
- [ ] The hub calls `openRound()` when the next spawn round opens, and `closeRound(id)` when it ends.
