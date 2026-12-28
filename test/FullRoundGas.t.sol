// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AuctionTest} from "./LiquidityMiningAuction.t.sol";

/// A full round at the real cap (MAX_PARTICIPANTS = 256): the worst-case
/// eviction (the smallest bid sits last, so the scan reads every slot) and
/// finalize over 256 participants, with gas ceilings well under the 30M block
/// gas limit and the hub's bid gas limit. Numbers are recorded in README.md.
contract FullRoundGasTest is AuctionTest {
    uint256 internal constant N = 256;
    /// Ceilings. Measured on v4 (README "Full-round gas"): eviction deposit 2,154,923,
    /// eviction deposit in the closing window (with the soft-close write) 2,161,882,
    /// finalize 1,984,953. The eviction ceiling is the hub's FULL_ROUND_BID_GAS_LIMIT
    /// (solana-vrf-avs api/auction/model.ts, the gas Pond asks wallets for on a
    /// full round); finalize gets the same ~20% headroom.
    uint256 internal constant EVICTION_DEPOSIT_GAS_CEILING = 2_600_000;
    uint256 internal constant FINALIZE_GAS_CEILING = 2_600_000;

    address[] internal bidders;

    function _fill() internal {
        // Bids rise with the index except the last one, which is the smallest:
        // the eviction scan cannot stop early and touches all 256 slots.
        for (uint256 i; i < N; ++i) {
            address who = address(uint160(0x10000 + i));
            bidders.push(who);
            _fund(who, 10 * ONE_T);
            uint256 amount = i == N - 1 ? ONE_T : ONE_T + (i + 1) * 1 ether;
            vm.prank(who);
            auction.deposit(1, amount, block.timestamp + 300);
        }
        assertEq(auction.participantCount(1), N);
    }

    function test_fullRound256_evictionAndFinalizeGas() public {
        assertEq(auction.MAX_PARTICIPANTS(), N);
        _fill();
        address newcomer = makeAddr("newcomer");
        _fund(newcomer, 10 * ONE_T);
        vm.prank(newcomer);
        uint256 g0 = gasleft();
        auction.deposit(1, 2 * ONE_T, block.timestamp + 300);
        uint256 evictGas = g0 - gasleft();
        // The smallest (the last filler) was evicted to a pull refund; the count stays at the cap.
        assertEq(auction.participantCount(1), N);
        assertEq(auction.getPosition(1, bidders[N - 1]), 0);
        assertEq(auction.refunds(bidders[N - 1]), ONE_T);
        emit log_named_uint("full-round eviction deposit gas (256 slots)", evictGas);
        assertLt(evictGas, EVICTION_DEPOSIT_GAS_CEILING, "eviction deposit gas");

        _endRound(auction, 1);
        uint256 g1 = gasleft();
        auction.finalize(1);
        uint256 finalizeGas = g1 - gasleft();
        assertEq(auction.getAuction(1).winner, newcomer);
        emit log_named_uint("finalize gas (256 participants)", finalizeGas);
        assertLt(finalizeGas, FINALIZE_GAS_CEILING, "finalize gas");
    }

    /// Worst case in the closing window: the eviction scan plus a soft-close extension write.
    function test_fullRound256_evictionWhileClosingGas() public {
        _fill();
        _close(auction, 1);
        vm.warp(auction.getAuction(1).expiresAt - 1);
        address newcomer = makeAddr("newcomer");
        _fund(newcomer, 10 * ONE_T);
        vm.prank(newcomer);
        uint256 g0 = gasleft();
        auction.deposit(1, 2 * ONE_T, block.timestamp + 300);
        uint256 evictGas = g0 - gasleft();
        assertEq(auction.getAuction(1).expiresAt, block.timestamp + 2 minutes);
        emit log_named_uint("closing-window eviction deposit gas (256 slots)", evictGas);
        assertLt(evictGas, EVICTION_DEPOSIT_GAS_CEILING, "closing eviction deposit gas");
    }
}
