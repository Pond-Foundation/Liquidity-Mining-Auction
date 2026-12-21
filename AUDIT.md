# Audit notes: LiquidityMiningAuction V3 + WarpRouter

Internal review notes, not an independent audit. An external review is still a release requirement.

## Scope

| File | Role |
| --- | --- |
| `contracts/LiquidityMiningAuction.sol` | 7-day English auction for PNDC with soft close, exit lock, fee vaults and the grace-period escape |
| `contracts/WarpRouter.sol` | Ownerless custody: PNDC → wPOND (wrapper `warp`) → deBridgeGate `send` to a pinned Solana receiver |
| `script/DeployEnglishV2.s.sol` | Deploys the router and then the auction, with a multisig owner from construction |

Out of scope: the wPOND wrapper `0x4E81…25F8`, deBridgeGate `0x43dE…98aA` and its Solana program, the AVS hub, and the Solana-side PoolVault. Mocks in `contracts/mocks/` are for tests only.

## Money flow

```
bidder --deposit--> Auction (escrow)
                      | finalize: highest bid wins (earliest total breaks ties)
                      |-- losers: exitAuction --> bidder
                      |-- within 14 d: sendToWarp --> WarpRouter.notifyWarp (pending[id])
                      |      anyone: bridge{fee} --> wrapper.warp --> deBridgeGate.send --> Solana receiver
                      |      30 d unbridged: router.reclaim --> recorded winner
                      `-- after 14 d, if never sent: reclaimWinningBid --> winner
```

## Threat model

| Actor | Can | Cannot |
| --- | --- | --- |
| Bidder | Bid, top up, exit until the last hour | Exit in the last hour, pull a winning stake, re-enter |
| Sniper | Bid in the final minutes | End a round with a last-second bid: every late bid buys rivals 15 more minutes, up to a 24 h cap |
| Anyone | `finalize`, `sendToWarp`, `bridge`, router `reclaim`, `claimFor` | Pick a recipient: every path pays a fixed address (winner, router, pinned receiver) |
| Auction owner (multisig) | Pause bids and `sendToWarp`, schedule future share/recipient/policy, recover true surplus | Change the warp sink, touch escrow or fee liabilities, change open-round terms, block refunds, settlement, claims or the escape |
| Router | — | It has no owner and no admin functions; every parameter is immutable |
| Wrapper owner EOA `0xc687…d78E` | Grant or revoke solver, so it can block bridging | Take PNDC held by the router (revoking solver leads to the 30-day `reclaim`) |
| deBridge | Delay or censor claims; change fees within its own governance | — (trusted for delivery, see below) |

## Invariants (tested)

1. Auction PNDC balance == `totalEscrowed` (invariant `invariant_solvency`, and the fuzz test for send vs reclaim).
2. Every live position is ≥ 1T PNDC (`invariant_minBidFloor`).
3. `expiresAt` never decreases and never exceeds `hardCloseAt` (`testFuzz_softCloseNeverExceedsCapOrShortens`).
4. Exits are impossible in the last `EXIT_LOCK_WINDOW`, and an extension can never reopen them, because `EXIT_LOCK_WINDOW > SOFT_CLOSE_WINDOW` (`testFuzz_exitLockBoundary`).
5. For a finalized round, at most one of `sendToWarp` or `reclaimWinningBid` succeeds. The choice depends only on time and never on pause state, and once the grace period ends the winner always has an exit (`testFuzz_sendAndReclaimMutuallyExclusive`).
6. Router: each `auctionId` is notified once and bridged or reclaimed once. PNDC balance ≥ `totalPending`. Only the auction can notify, and only for PNDC already received. `bridge` leaves no PNDC, wPOND or ETH behind, and the caller pays exactly `quoteFee()`.
7. 18→3 decimals: lots must be multiples of 1e15 (always true for whole-billion bids) or `notifyWarp` reverts. `wpondOut == pndcIn / 1e15` is checked after `warp`.

## Wrapper behaviour, verified on a mainnet fork (2026-12-20)

- `0x4c68aafd(address,bool)` is owner-only (`Ownable: caller is not the owner`) and sets `solver(addr)`, so it is `setSolver`.
- `warp(uint256)` (`0xe5d6bf02`) is solver-only. It pulls the full amount with `transferFrom` and mints `floor(amount / 1e15)`. The remainder is not refunded, which is why the router rejects dust.
- `0x204ab13f(uint256)` burns N raw wPOND and returns **N raw PNDC**, with no ×1e15 scaling (a 1000-unit call returned 1000 wei PNDC). Treat it as unsafe; the router never calls it. Report this to the wrapper owner.
- `owner()` = `0xc687f96D50f70E20bd2C038901BF13a6c5E6d78E` (an EOA), and the owner is itself a solver.

## deBridgeGate parameters (v4.2.1, read on-chain)

- `send(address token, uint256 amount, uint256 chainIdTo, bytes receiver, bytes permitEnvelope, bool useAssetFee, uint32 referralCode, bytes autoParams) payable returns (bytes32 submissionId)`
- The router calls `send(wPOND, wpondOut, 7565164, abi.encodePacked(solanaReceiver), "", false, 0, "")` with `value = quoteFee()`.
- `quoteFee()` = `getChainToConfig(7565164).fixedNativeFee`, or `globalFixedNativeFee` (currently 0.001 ETH; the Solana chain fee is 0) if that is zero, minus the `feeDiscount(router)` bps. Solana `isSupported = true`.
- Transfer fee: `globalTransferFeeBps = 10`, deducted from the wPOND amount, so the Solana credit is 99.9 % of `wpondOut`. The `Bridged.wpondOut` field is the amount sent, before this fee.
- The gate already holds about 27.8T wPOND (`getDebridge(keccak(1, wPOND)).balance` matches). wPOND is native on Ethereum and deBridge-minted on Solana (`3JgF…qUoq`).

## Trust assumptions

1. **Wrapper owner EOA.** A single key can revoke solver and halt bridging, change wrapper behaviour if upgradeable (no proxy was detected), or misuse `0x204ab13f`. Mitigation: the 30-day router `reclaim` to the winner. PNDC never sits with that key.
2. **deBridge.** Validators must sign the submission and someone must claim it on Solana. The router uses empty `autoParams`, so no execution fee is paid to claimers. **Not verified:** whether deBridge infrastructure claims plain Solana-bound transfers automatically, whether the receiver must be the wallet pubkey or a token account, and who pays rent for the ATA. The docs we could reach describe EVM claims as permissionless ("anyone who is willing to pay the gas") or triggered by `executionFee`, but nothing Solana-specific. Do not launch until one small real transfer confirms the Solana claim path and the receiver encoding.
3. **Receiver correctness.** `solanaReceiver` is immutable. A wrong pubkey means permanently misdirected funds, so verify it from two independent sources before deploying.
4. **Fee token.** It must be a plain ERC-20 without fee-on-transfer (exact-transfer checks revert otherwise).
5. **Auction owner multisig.** It can pause, which delays `sendToWarp`. After 14 days the winner can exit regardless.

## Residual risks and notes

- A winner whose stake is never sent within 14 days gets the PNDC back and keeps any fees already funded; new funding is blocked. Off-chain fee funding should wait until `sentToWarp`.
- Soft close can stretch a round by up to 24 h, which delays the next round's start by the same amount.
- If a round's PNDC is reclaimed from the router after 30 days, the auction still shows `sentToWarp = true`. Indexers should read `router.reclaimed(id)`.
- `finalize` iterates over at most 256 participants (well under 5M gas, tested).

## Release checklist

- [ ] Independent audit of both contracts; resolve all findings.
- [ ] Confirm `WARP_SOLANA_RECEIVER` (bytes32 of the Gigaswap pubkey) from two sources.
- [ ] Do one small manual deBridgeGate send of wPOND to Solana and confirm the claim mechanics, receiver encoding and ATA. Update the hub if a claim step is needed.
- [ ] Deploy the multisig first. Run `DeployEnglishV2` as a simulation, then broadcast with a hardware wallet or keystore. Record the receipts.
- [ ] Verify both contracts' sources on Etherscan (same solc 0.8.26, optimizer 200).
- [ ] Wrapper owner calls `0x4c68aafd(router, true)`, then confirm `solver(router) == true`.
- [ ] Confirm `auction.owner() == multisig`, `auction.warpSink() == router`, `router.auction() == auction`, `router.solanaReceiver()`, and that the auction is paused.
- [ ] Register addresses, creation blocks and the ABI in Pond/AVS; the hub calls `sendToWarp` and then `bridge{value: quoteFee()}` well inside 14 days.
- [ ] Multisig calls `setPaused(false)` to launch.
