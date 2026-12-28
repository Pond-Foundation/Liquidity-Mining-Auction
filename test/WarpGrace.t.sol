// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test} from "forge-std/Test.sol";
import {AuctionTest} from "./LiquidityMiningAuction.t.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockWarpSink} from "../contracts/mocks/MockWarpSink.sol";

contract WarpGraceTest is AuctionTest {
    function _settle(address w, uint256 amt) internal returns (uint256 fin) {
        _deposit(w, amt);
        _endRound(auction, 1); auction.finalize(1);
        fin = block.timestamp;
    }

    /// PoC regression (round-8 grade): a pause longer than 14 days used to let the winner
    /// reclaim, so the lot never warped. The paused time is now credited.
    function test_poc_longPauseNoLongerForcesReclaim() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        assertEq(auction.warpDeadline(1), fin + 14 days);
        vm.warp(fin + 1 days);
        auction.setPaused(true);
        vm.warp(fin + 16 days); // 15 days paused, past the old 14-day deadline
        vm.prank(bob); vm.expectRevert("grace period active"); auction.reclaimWinningBid(1);
        auction.setPaused(false);
        assertEq(auction.warpDeadline(1), fin + 14 days + 15 days);
        vm.prank(bob); vm.expectRevert("grace period active"); auction.reclaimWinningBid(1);
        auction.sendToWarp(1);
        assertTrue(auction.getAuction(1).sentToWarp);
    }

    function test_deadlineMovesWhilePausedAndStopsAtCap() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        auction.setPaused(true);
        vm.warp(fin + 10 days);
        assertEq(auction.warpDeadline(1), fin + 24 days);
        vm.warp(fin + 40 days);
        assertEq(auction.warpDeadline(1), fin + 44 days); // capped at 30 days of credit
        vm.warp(fin + 44 days);
        vm.prank(bob); auction.reclaimWinningBid(1); // escape works while still paused
        assertTrue(auction.winnerReclaimed(1));
    }

    function test_repeatedPausesShareOneCap() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        for (uint256 i; i < 5; ++i) { // 5 x 10 days paused, 1 s running between them
            auction.setPaused(true);
            vm.warp(block.timestamp + 10 days);
            auction.setPaused(false);
            vm.warp(block.timestamp + 1);
        }
        assertEq(auction.totalPausedTime(), 50 days);
        assertEq(auction.warpDeadline(1), fin + 44 days);
        assertGe(block.timestamp, fin + 44 days);
        vm.expectRevert("warp window closed"); auction.sendToWarp(1);
        vm.prank(bob); auction.reclaimWinningBid(1);
    }

    /// Round-15 finding: a pause after the deadline used to move it forward again, closing the
    /// open reclaim and reopening sendToWarp. Once passed, the deadline is final.
    function test_pauseAfterDeadlineKeepsReclaimOpen() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        auction.setPaused(true);
        vm.warp(fin + 3 days);
        auction.setPaused(false); // 3 days credited (the pause began before the deadline)
        assertEq(auction.warpDeadline(1), fin + 17 days);
        vm.warp(fin + 18 days); // deadline passed: reclaim is open
        uint256 deadline = auction.warpDeadline(1);
        assertLt(deadline, block.timestamp);
        auction.setPaused(true);
        vm.warp(fin + 25 days);
        assertEq(auction.warpDeadline(1), deadline, "a pause after the deadline adds nothing");
        auction.setPaused(false);
        assertEq(auction.warpDeadline(1), deadline);
        vm.expectRevert("warp window closed"); auction.sendToWarp(1);
        auction.setPaused(true); // and again, while paused: the escape works
        vm.warp(fin + 26 days);
        assertEq(auction.warpDeadline(1), deadline);
        vm.prank(bob); auction.reclaimWinningBid(1);
        assertTrue(auction.winnerReclaimed(1));
    }

    function test_pauseBeforeDeadlineStillExtendsIt() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        vm.warp(fin + 13 days); // one day before the deadline
        auction.setPaused(true);
        vm.warp(fin + 20 days);
        assertEq(auction.warpDeadline(1), fin + 21 days); // moves with the clock while paused
        auction.setPaused(false);
        assertEq(auction.warpDeadline(1), fin + 21 days);
        vm.prank(bob); vm.expectRevert("grace period active"); auction.reclaimWinningBid(1);
        auction.sendToWarp(1);
        assertTrue(auction.getAuction(1).sentToWarp);
    }

    function test_pauseCreditStopsAfterMaxPauses() public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        for (uint256 i; i < 40; ++i) { // 40 x 1 hour paused before the deadline
            auction.setPaused(true);
            vm.warp(block.timestamp + 1 hours);
            auction.setPaused(false);
            vm.warp(block.timestamp + 1);
        }
        // Only the first 32 pauses are credited (gas bound; later ones only favor the winner).
        assertEq(auction.warpDeadline(1), fin + 14 days + 32 hours);
    }

    function test_pauseBeforeFinalizeIsNotCredited() public {
        _deposit(bob, 2 * ONE_T);
        auction.setPaused(true);
        vm.warp(block.timestamp + 3 days);
        auction.setPaused(false); // round clock credited instead
        _endRound(auction, 1); auction.finalize(1);
        assertEq(auction.warpDeadline(1), block.timestamp + 14 days);
    }

    function test_warpDeadlineRequiresFinalized() public {
        vm.expectRevert("not finalized"); auction.warpDeadline(1);
    }

    /// Random pause schedule: exactly one of send/reclaim is possible at any time, the split is
    /// warpDeadline, and the escape is always open by finalizedAt + 44 days.
    function testFuzz_pauseScheduleKeepsBoundedEscape(uint256[6] memory gaps, uint256 probe) public {
        uint256 fin = _settle(bob, 2 * ONE_T);
        for (uint256 i; i < gaps.length; ++i) {
            vm.warp(block.timestamp + bound(gaps[i], 0, 12 days));
            auction.setPaused(i % 2 == 0);
        }
        uint256 d = auction.warpDeadline(1);
        assertGe(d, fin + 14 days);
        assertLe(d, fin + 44 days);
        vm.warp(block.timestamp + bound(probe, 0, 50 days));
        d = auction.warpDeadline(1);
        bool paused = auction.isPaused();
        bool sent; bool reclaimed;
        try auction.sendToWarp(1) { sent = true; } catch {}
        vm.prank(bob);
        try auction.reclaimWinningBid(1) { reclaimed = true; } catch {}
        assertFalse(sent && reclaimed);
        if (block.timestamp >= d) assertTrue(reclaimed);
        else if (!paused) assertTrue(sent);
        if (block.timestamp >= fin + 44 days) assertTrue(reclaimed); // bounded worst case
    }
}

/// The handler owns the auction so it can pause and unpause at random.
contract WarpGraceHandler is Test {
    LiquidityMiningAuction public auction;
    MockERC20 public pndc;
    address public bidder = makeAddr("graceBidder");
    address public keeper = makeAddr("graceKeeper");
    uint256 constant ONE_T = 1_000_000_000_000 ether;
    uint256[] public finalizedIds;
    uint256 public ghostEscrowed;

    constructor(MockERC20 p, address sink, MockERC20 feeTok) {
        pndc = p;
        auction = new LiquidityMiningAuction(address(p), address(feeTok),
            LiquidityMiningAuction.Terms(sink, address(this), 10000, keccak256("p")), address(this));
        auction.setRoundKeeper(keeper);
        auction.setPaused(false);
        vm.prank(keeper); auction.openRound();
        vm.prank(bidder); pndc.approve(address(auction), type(uint256).max);
    }
    function finalizedCount() external view returns (uint256) { return finalizedIds.length; }

    function bid() external {
        uint256 id = auction.currentAuctionId();
        if (auction.isPaused() || block.timestamp >= auction.getAuction(id).expiresAt) return;
        if (auction.getPosition(id, bidder) > 0) return;
        pndc.mint(bidder, ONE_T);
        vm.prank(bidder);
        try auction.deposit(id, ONE_T, block.timestamp + 300) { ghostEscrowed += ONE_T; } catch {}
    }
    function settle() external {
        uint256 id = auction.currentAuctionId();
        try auction.finalize(id) { if (auction.getAuction(id).winner != address(0)) finalizedIds.push(id); } catch {}
    }
    function pause(bool on) external { auction.setPaused(on); }
    /// Spawn rounds open and close at random (the keeper's calls).
    function open() external { vm.prank(keeper); try auction.openRound() {} catch {} }
    function close() external { uint256 id = auction.currentAuctionId(); vm.prank(keeper); try auction.closeRound(id) {} catch {} }
    function warpTime(uint256 secs) external { vm.warp(block.timestamp + (secs % 20 days)); }
    function send(uint256 k) external {
        if (finalizedIds.length == 0) return;
        uint256 id = finalizedIds[k % finalizedIds.length];
        uint256 amt = auction.getPosition(id, bidder);
        try auction.sendToWarp(id) { ghostEscrowed -= amt; } catch {}
    }
    function reclaim(uint256 k) external {
        if (finalizedIds.length == 0) return;
        uint256 id = finalizedIds[k % finalizedIds.length];
        uint256 amt = auction.getPosition(id, bidder);
        vm.prank(bidder);
        try auction.reclaimWinningBid(id) { ghostEscrowed -= amt; } catch {}
    }
}

contract WarpGraceInvariantTest is Test {
    WarpGraceHandler internal handler;
    MockERC20 internal pndc;

    function setUp() public {
        pndc = new MockERC20("Pond Coin", "PNDC");
        handler = new WarpGraceHandler(pndc, address(new MockWarpSink()), new MockERC20("Fee", "FEE"));
        targetContract(address(handler));
    }

    /// Every finalized round's warp deadline lies in [finalizedAt + 14 d, finalizedAt + 44 d],
    /// and no round is ever both sent and reclaimed.
    function invariant_warpDeadlineBoundedAndExclusive() public view {
        LiquidityMiningAuction a = handler.auction();
        for (uint256 i; i < handler.finalizedCount(); ++i) {
            uint256 id = handler.finalizedIds(i);
            uint256 fin = a.finalizedAt(id);
            uint256 d = a.warpDeadline(id);
            assertGe(d, fin + a.WARP_GRACE_PERIOD());
            assertLe(d, fin + a.WARP_GRACE_PERIOD() + a.MAX_WARP_PAUSE_CREDIT());
            assertFalse(a.getAuction(id).sentToWarp && a.winnerReclaimed(id));
        }
    }

    /// A winner whose stake was neither sent nor reclaimed is never past the bounded escape
    /// without being able to reclaim.
    function invariant_escapeOpenAfterWorstCase() public view {
        LiquidityMiningAuction a = handler.auction();
        for (uint256 i; i < handler.finalizedCount(); ++i) {
            uint256 id = handler.finalizedIds(i);
            if (a.getAuction(id).sentToWarp || a.winnerReclaimed(id)) continue;
            if (block.timestamp >= a.finalizedAt(id) + 44 days) assertLe(a.warpDeadline(id), block.timestamp);
        }
    }

    function invariant_balanceMatchesEscrow() public view {
        assertEq(pndc.balanceOf(address(handler.auction())), handler.ghostEscrowed());
        assertEq(pndc.balanceOf(address(handler.auction())), handler.auction().totalEscrowed());
    }
}
