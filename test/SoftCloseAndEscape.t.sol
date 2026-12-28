// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {AuctionTest} from "./LiquidityMiningAuction.t.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {MockWarpSink} from "../contracts/mocks/MockWarpSink.sol";

contract SoftCloseAndEscapeTest is AuctionTest {
    function _end() internal view returns (uint256) { return auction.getAuction(1).expiresAt; }
    function _settle(address winner, uint256 amt) internal {
        _deposit(winner, amt);
        _endRound(auction, 1); auction.finalize(1);
    }

    /* ------------------------------------------------ soft close (closing window) */

    function test_constantsAreConsistent() public {
        assertEq(auction.SOFT_CLOSE_WINDOW(), 2 minutes);
        assertEq(auction.MAX_EXTENSION(), 10 minutes);
        assertEq(auction.EXIT_LOCK_WINDOW(), 5 minutes);
        assertEq(auction.CLOSING_WINDOW(), 5 minutes);
        assertEq(auction.WARP_GRACE_PERIOD(), 14 days);
        assertGt(auction.EXIT_LOCK_WINDOW(), auction.SOFT_CLOSE_WINDOW());
        _close(auction, 1);
        assertEq(_end(), block.timestamp + 5 minutes);
        assertEq(auction.hardCloseAt(1), _end() + 10 minutes);
    }

    function test_bidBeforeWindowDoesNotExtend() public {
        _close(auction, 1);
        uint256 end = _end();
        vm.warp(end - 2 minutes);
        _deposit(alice, ONE_T);
        assertEq(_end(), end);
    }

    function test_lateBidExtendsToTwoMinutes() public {
        _close(auction, 1);
        vm.warp(_end() - 1);
        _deposit(alice, ONE_T);
        assertEq(_end(), block.timestamp + 2 minutes);
        // outbid right before the new end: extends again
        vm.warp(_end() - 10);
        _deposit(bob, 2 * ONE_T);
        assertEq(_end(), block.timestamp + 2 minutes);
        vm.warp(_end()); auction.finalize(1);
        assertEq(auction.getAuction(1).winner, bob);
    }

    function test_extensionIsHardCapped() public {
        _close(auction, 1);
        uint256 cap = auction.hardCloseAt(1);
        address[2] memory who = [alice, bob];
        uint256 i;
        while (block.timestamp < cap) {
            vm.warp(_end() - 1);
            if (block.timestamp >= _end()) break;
            pndc.mint(who[i % 2], ONE_T);
            _deposit(who[i % 2], ONE_T);
            assertLe(_end(), cap);
            ++i;
            if (_end() == cap) break;
        }
        assertEq(_end(), cap);
        vm.warp(cap);
        vm.prank(alice); vm.expectRevert("auction ended"); auction.deposit(1, ONE_T, block.timestamp + 300);
        auction.finalize(1);
    }

    function test_hardCloseIsSetByCloseRound() public {
        LiquidityMiningAuction fresh = new LiquidityMiningAuction(address(pndc), address(fee), _terms(warp), address(this));
        vm.warp(block.timestamp + 3 days);
        _launch(fresh);
        assertEq(fresh.hardCloseAt(1), type(uint256).max);
        vm.warp(block.timestamp + 69 minutes);
        _close(fresh, 1);
        assertEq(fresh.hardCloseAt(1), block.timestamp + 5 minutes + 10 minutes);
    }

    function testFuzz_softCloseNeverExceedsCapOrShortens(uint256[6] memory offsets) public {
        _close(auction, 1);
        for (uint256 k; k < offsets.length; ++k) {
            uint256 end = _end();
            uint256 back = bound(offsets[k], 1, 10 minutes);
            uint256 at = end > back ? end - back : end - 1;
            if (at > block.timestamp) vm.warp(at);
            if (block.timestamp >= end) break;
            address who = address(uint160(0xA000 + k));
            pndc.mint(who, ONE_T);
            vm.startPrank(who); pndc.approve(address(auction), ONE_T); auction.deposit(1, ONE_T, block.timestamp + 300); vm.stopPrank();
            uint256 newEnd = _end();
            assertGe(newEnd, end);
            assertLe(newEnd, auction.hardCloseAt(1));
            if (end - block.timestamp < 2 minutes) assertEq(newEnd, _min(block.timestamp + 2 minutes, auction.hardCloseAt(1)));
            else assertEq(newEnd, end);
        }
    }

    /* ------------------------------------------------ exit lock */

    function test_exitLockedForWholeClosingWindow() public {
        _deposit(alice, 3 * ONE_T);
        _close(auction, 1);
        vm.prank(alice); vm.expectRevert("exit locked"); auction.exit();
        vm.warp(_end() - 1);
        vm.prank(alice); vm.expectRevert("exit locked"); auction.exit();
    }

    function test_exitAllowedJustBeforeClose() public {
        _deposit(alice, 3 * ONE_T);
        vm.warp(block.timestamp + 69 minutes - 1);
        vm.prank(alice); auction.exit();
        assertEq(auction.getPosition(1, alice), 0);
    }

    function test_fakeHighBidCannotBePulledAfterExtension() public {
        _deposit(alice, ONE_T);
        _close(auction, 1);
        vm.warp(_end() - 1 minutes);
        _deposit(bob, 4 * ONE_T); // last-second "fake" high bid
        vm.prank(bob); vm.expectRevert("exit locked"); auction.exit();
        vm.warp(_end()); auction.finalize(1);
        assertEq(auction.getAuction(1).winner, bob);
        vm.prank(bob); vm.expectRevert("winner locked"); auction.exitAuction(1);
    }

    /// Exits are open until closeRound and locked from then until settlement, wherever it falls.
    function testFuzz_exitLockBoundary(uint256 closeAfter, uint256 tryAfter) public {
        _deposit(alice, ONE_T);
        uint256 t0 = block.timestamp;
        closeAfter = bound(closeAfter, 0, 2 hours);
        tryAfter = bound(tryAfter, 0, 2 hours);
        if (tryAfter < closeAfter) {
            vm.warp(t0 + tryAfter);
            vm.prank(alice); auction.exit();
            assertEq(auction.getPosition(1, alice), 0);
            return;
        }
        vm.warp(t0 + closeAfter);
        _close(auction, 1);
        uint256 at = t0 + tryAfter;
        if (at >= _end()) at = _end() - 1;
        vm.warp(at);
        vm.prank(alice); vm.expectRevert("exit locked"); auction.exit();
    }

    /* ------------------------------------------------ grace escape */

    function test_sendToWarpNotifiesSink() public {
        _settle(bob, 2 * ONE_T);
        auction.sendToWarp(1);
        assertEq(MockWarpSink(warp).calls(), 1);
        assertEq(MockWarpSink(warp).lastAuctionId(), 1);
        assertEq(MockWarpSink(warp).lastAmount(), 2 * ONE_T);
    }

    function test_sinkRevertRollsBackSend() public {
        _settle(bob, 2 * ONE_T);
        MockWarpSink(warp).setRevert(true);
        vm.expectRevert("sink reverted"); auction.sendToWarp(1);
        assertEq(pndc.balanceOf(address(auction)), 2 * ONE_T);
        assertFalse(auction.getAuction(1).sentToWarp);
    }

    function test_winnerCannotReclaimDuringGrace() public {
        _settle(bob, 2 * ONE_T);
        vm.warp(block.timestamp + 14 days - 1);
        vm.prank(bob); vm.expectRevert("grace period active"); auction.reclaimWinningBid(1);
    }

    function test_winnerReclaimsAfterGraceEvenWhilePaused() public {
        _settle(bob, 2 * ONE_T);
        auction.setPaused(true);
        // paused time is credited to the warp deadline, capped at 30 days: 14 + 30 = 44 days
        vm.warp(block.timestamp + 44 days - 1);
        vm.prank(bob); vm.expectRevert("grace period active"); auction.reclaimWinningBid(1);
        vm.warp(block.timestamp + 1);
        vm.prank(alice); vm.expectRevert("only winner"); auction.reclaimWinningBid(1);
        uint256 before = pndc.balanceOf(bob);
        vm.prank(bob); auction.reclaimWinningBid(1);
        assertEq(pndc.balanceOf(bob), before + 2 * ONE_T);
        assertEq(auction.totalEscrowed(), 0);
        assertTrue(auction.winnerReclaimed(1));
        vm.prank(bob); vm.expectRevert("already settled"); auction.reclaimWinningBid(1);
        auction.setPaused(false);
        vm.expectRevert("reclaimed"); auction.sendToWarp(1);
        fee.mint(address(this), 1 ether); fee.approve(address(auction), 1 ether);
        vm.expectRevert("not sent to warp"); auction.depositFee(1, 1 ether); // winner keeps no fee rights
        assertEq(auction.getFeeVault(1).funded, 0);
    }

    function test_sendToWarpClosesAtGraceDeadline() public {
        _settle(bob, 2 * ONE_T);
        vm.warp(block.timestamp + 14 days);
        vm.expectRevert("warp window closed"); auction.sendToWarp(1);
    }

    function test_reclaimBlockedAfterSend() public {
        _settle(bob, 2 * ONE_T);
        auction.sendToWarp(1);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob); vm.expectRevert("already settled"); auction.reclaimWinningBid(1);
    }

    function test_noWinnerNoReclaim() public {
        _endRound(auction, 1); auction.finalize(1);
        vm.warp(block.timestamp + 15 days);
        vm.prank(address(0)); vm.expectRevert("only winner"); auction.reclaimWinningBid(1);
    }

    /// Exactly one of sendToWarp / reclaimWinningBid succeeds, decided only by time.
    function testFuzz_sendAndReclaimMutuallyExclusive(uint256 delay, bool paused, bool trySendFirst) public {
        _settle(bob, 2 * ONE_T);
        delay = bound(delay, 0, 40 days);
        vm.warp(block.timestamp + delay);
        if (paused) auction.setPaused(true);
        bool inWindow = delay < 14 days;
        uint256 successes;
        for (uint256 r; r < 2; ++r) {
            bool doSend = (r == 0) == trySendFirst;
            if (doSend) { try auction.sendToWarp(1) { ++successes; assertTrue(inWindow && !paused); } catch {} }
            else { vm.prank(bob); try auction.reclaimWinningBid(1) { ++successes; assertFalse(inWindow); } catch {} }
        }
        assertLe(successes, 1);
        if (!inWindow) assertEq(successes, 1); // winner always has a way out after the deadline
        assertEq(pndc.balanceOf(address(auction)), auction.totalEscrowed());
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) { return a < b ? a : b; }
}

contract PauseClockAndFeeGuardTest is AuctionTest {
    function test_unpauseGivesBackPausedTime() public {
        _close(auction, 1);
        uint256 end = auction.getAuction(1).expiresAt; uint256 cap = auction.hardCloseAt(1);
        vm.warp(block.timestamp + 1 minutes);
        auction.setPaused(true);
        assertEq(auction.pausedAt(), block.timestamp);
        vm.warp(block.timestamp + 3 days);
        auction.setPaused(true); // repeated pause keeps the original start
        vm.warp(block.timestamp + 1 days);
        auction.setPaused(false);
        assertEq(auction.getAuction(1).expiresAt, end + 4 days);
        assertEq(auction.hardCloseAt(1), cap + 4 days);
        assertEq(auction.pausedAt(), 0);
        auction.setPaused(false); // no-op when already running
        assertEq(auction.getAuction(1).expiresAt, end + 4 days);
    }

    /// PoC regression (round-3 grade): a pause running past expiresAt must not let anyone
    /// settle mid-pause and skip the unpause clock credit.
    function test_poc_finalizeBlockedDuringPauseThenEndMoves() public {
        _deposit(alice, ONE_T);
        _close(auction, 1);
        uint256 end = auction.getAuction(1).expiresAt;
        vm.warp(end - 2 minutes);
        auction.setPaused(true);
        vm.warp(end + 1 days);
        vm.expectRevert("paused"); auction.finalize(1);
        assertFalse(auction.getAuction(1).finalized);
        vm.warp(end + 3 days);
        auction.setPaused(false);
        uint256 newEnd = auction.getAuction(1).expiresAt;
        assertEq(newEnd, end + 3 days + 2 minutes); // the paused time is credited
        assertEq(newEnd - block.timestamp, 2 minutes); // exactly the 2 min that were left at pause
        vm.expectRevert("not ended"); auction.finalize(1);
        _deposit(bob, 2 * ONE_T); // bidding resumes in the credited time
        vm.warp(newEnd); auction.finalize(1);
        assertEq(auction.getAuction(1).winner, bob);
    }

    /// A pause that never ends cannot freeze escrow: after PAUSE_SETTLEMENT_DELAY settlement
    /// reopens. The next round waits for the unpause and the next spawn round.
    function test_longPauseReopensSettlement_nextRoundWaitsForUnpause() public {
        _deposit(alice, ONE_T);
        _close(auction, 1);
        auction.setPaused(true);
        uint256 p0 = block.timestamp;
        vm.warp(p0 + 30 days - 1);
        vm.expectRevert("paused"); auction.finalize(1);
        vm.warp(p0 + 30 days);
        auction.finalize(1);
        vm.prank(keeper); vm.expectRevert("paused"); auction.openRound();
        vm.warp(block.timestamp + 2 days);
        auction.setPaused(false);
        _open(auction);
        assertEq(auction.getAuction(2).expiresAt, type(uint256).max);
        assertEq(auction.getAuction(2).startAt, block.timestamp);
    }

    /// A long pause of an open round never freezes escrow either: exits stay open.
    function test_longPauseOfOpenRoundKeepsExitsOpen() public {
        _deposit(alice, ONE_T);
        auction.setPaused(true);
        vm.warp(block.timestamp + 60 days);
        vm.expectRevert("not ended"); auction.finalize(1);
        vm.prank(alice); auction.exit();
        assertEq(auction.totalEscrowed(), 0);
    }

    function test_pausedExitUsesFrozenClock() public {
        _deposit(alice, ONE_T); _deposit(bob, ONE_T);
        _close(auction, 1);
        uint256 end = auction.getAuction(1).expiresAt;
        vm.warp(end - 1 minutes); // inside the exit lock
        auction.setPaused(true);
        vm.warp(end + 5 days);
        vm.prank(alice); vm.expectRevert("exit locked"); auction.exit();
        auction.setPaused(false);
        vm.prank(alice); vm.expectRevert("exit locked"); auction.exit();
        // and a pause of an open round keeps exits open however long it runs
        LiquidityMiningAuction fresh = new LiquidityMiningAuction(address(pndc), address(fee), _terms(warp), address(this));
        _launch(fresh);
        vm.startPrank(carol); pndc.approve(address(fresh), ONE_T); fresh.deposit(1, ONE_T, block.timestamp + 300); vm.stopPrank();
        fresh.setPaused(true);
        vm.warp(block.timestamp + 30 days);
        vm.prank(carol); fresh.exit();
        assertEq(fresh.getPosition(1, carol), 0);
    }

    function testFuzz_pauseNeverShortensOrReopensExpired(uint256 before, uint256 len) public {
        _close(auction, 1);
        before = bound(before, 0, 10 minutes); len = bound(len, 1, 10 days);
        uint256 end = auction.getAuction(1).expiresAt;
        vm.warp(block.timestamp + before);
        auction.setPaused(true);
        vm.warp(block.timestamp + len);
        auction.setPaused(false);
        uint256 newEnd = auction.getAuction(1).expiresAt;
        assertEq(newEnd, end + len);
        if (block.timestamp - len >= end) assertLe(newEnd, block.timestamp); // was already over at pause
        else assertEq(newEnd - block.timestamp, end - (block.timestamp - len)); // remaining time preserved
    }

    function testFuzz_pauseNeverMovesOpenRound(uint256 before, uint256 len) public {
        before = bound(before, 0, 10 days); len = bound(len, 1, 10 days);
        vm.warp(block.timestamp + before);
        auction.setPaused(true);
        vm.warp(block.timestamp + len);
        auction.setPaused(false);
        assertEq(auction.getAuction(1).expiresAt, type(uint256).max);
        assertEq(auction.hardCloseAt(1), type(uint256).max);
    }

    function test_depositFeeRequiresSentAndBridged() public {
        _deposit(bob, 2 * ONE_T);
        _endRound(auction, 1); auction.finalize(1);
        fee.mint(address(this), 2 ether); fee.approve(address(auction), 2 ether);
        vm.expectRevert("not sent to warp"); auction.depositFee(1, 1 ether);
        MockWarpSink(warp).setAutoBridge(false);
        auction.sendToWarp(1);
        vm.expectRevert("not bridged"); auction.depositFee(1, 1 ether);
        // router returns the lot to the winner (never bridged): fees can never be funded
        MockWarpSink(warp).simulateReclaim(1);
        vm.expectRevert("not bridged"); auction.depositFee(1, 1 ether);
        assertEq(auction.getFeeVault(1).funded, 0);
        assertEq(auction.totalFeeLiability(), 0);
    }

    function test_depositFeeAfterBridge() public {
        _deposit(bob, 2 * ONE_T);
        _endRound(auction, 1); auction.finalize(1);
        auction.sendToWarp(1); // mock bridges immediately
        fee.mint(address(this), 1 ether); fee.approve(address(auction), 1 ether);
        auction.depositFee(1, 1 ether);
        auction.claimFor(1);
        assertEq(fee.balanceOf(bob), 1 ether);
    }
}
