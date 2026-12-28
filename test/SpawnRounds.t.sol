// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {AuctionTest} from "./LiquidityMiningAuction.t.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";

/// @notice v4: rounds follow Pond spawn rounds (owner ruling 2026-12-27). The keeper opens a
/// round on spawn open and closes it on spawn end; there is no maximum round length.
contract SpawnRoundsTest is AuctionTest {
    event AuctionStarted(uint256 indexed auctionId, uint256 startAt, uint256 expiresAt);
    event RoundClosing(uint256 indexed auctionId, uint256 expiresAt, uint256 hardCloseAt);
    event RoundKeeperSet(address indexed previousKeeper, address indexed newKeeper);

    function _fresh() internal returns (LiquidityMiningAuction a) {
        a = new LiquidityMiningAuction(address(pndc), address(fee), _terms(warp), address(this));
    }

    function test_timers() public view {
        assertEq(auction.CLOSING_WINDOW(), 5 minutes);
        assertEq(auction.SOFT_CLOSE_WINDOW(), 2 minutes);
        assertEq(auction.EXIT_LOCK_WINDOW(), 5 minutes);
        assertEq(auction.MAX_EXTENSION(), 10 minutes);
        // Exits lock the instant closing starts, and an extension never reopens them.
        assertGe(auction.CLOSING_WINDOW(), auction.EXIT_LOCK_WINDOW());
        assertGt(auction.EXIT_LOCK_WINDOW(), auction.SOFT_CLOSE_WINDOW());
    }

    /* ------------------------------------------------------- keeper role */

    function test_setRoundKeeper_onlyOwner_notZero_notOwner() public {
        LiquidityMiningAuction a = _fresh();
        assertEq(a.roundKeeper(), address(0));
        vm.prank(alice);
        vm.expectRevert("not owner");
        a.setRoundKeeper(alice);
        vm.expectRevert("invalid keeper");
        a.setRoundKeeper(address(0));
        vm.expectRevert("invalid keeper");
        a.setRoundKeeper(address(this)); // the owner cannot also be the keeper
        vm.expectEmit(true, true, false, false, address(a));
        emit RoundKeeperSet(address(0), keeper);
        a.setRoundKeeper(keeper);
        assertEq(a.roundKeeper(), keeper);
    }

    function test_noKeeperSet_nobodyOpens() public {
        LiquidityMiningAuction a = _fresh();
        a.setPaused(false);
        vm.expectRevert("not round keeper");
        a.openRound(); // the owner is not the keeper
        vm.prank(address(0));
        vm.expectRevert("not round keeper");
        a.openRound(); // an unset keeper (zero) never matches
    }

    function test_onlyKeeperOpensAndCloses() public {
        vm.prank(alice);
        vm.expectRevert("not round keeper");
        auction.closeRound(1);
        vm.expectRevert("not round keeper");
        auction.closeRound(1); // owner too
        _endRound(auction, 1);
        auction.finalize(1);
        vm.prank(alice);
        vm.expectRevert("not round keeper");
        auction.openRound();
        vm.expectRevert("not round keeper");
        auction.openRound();
        _open(auction);
        assertEq(auction.currentAuctionId(), 2);
    }

    function test_keeperRotation() public {
        address next = makeAddr("next-keeper");
        vm.expectEmit(true, true, false, false, address(auction));
        emit RoundKeeperSet(keeper, next);
        auction.setRoundKeeper(next);
        vm.prank(keeper);
        vm.expectRevert("not round keeper");
        auction.closeRound(1); // the old key is out at once
        vm.prank(next);
        auction.closeRound(1);
    }

    /* ---------------------------------------------------------- opening */

    function test_openRound_refusedBeforeLaunch() public {
        LiquidityMiningAuction a = _fresh();
        a.setRoundKeeper(keeper);
        assertEq(a.currentAuctionId(), 0); // the constructor opens nothing
        vm.prank(keeper);
        vm.expectRevert("paused");
        a.openRound(); // starts paused
        a.setPaused(false);
        a.setPaused(true);
        vm.prank(keeper);
        vm.expectRevert("paused");
        a.openRound();
        a.setPaused(false);
        vm.expectEmit(true, false, false, true, address(a));
        emit AuctionStarted(1, block.timestamp, type(uint256).max);
        vm.prank(keeper);
        a.openRound();
        assertEq(a.currentAuctionId(), 1);
    }

    function test_openRound_refusedWhileRoundUnfinalized() public {
        vm.prank(keeper);
        vm.expectRevert("round in progress");
        auction.openRound(); // open
        _close(auction, 1);
        vm.prank(keeper);
        vm.expectRevert("round in progress");
        auction.openRound(); // closing
        vm.warp(auction.getAuction(1).expiresAt);
        vm.prank(keeper);
        vm.expectRevert("round in progress");
        auction.openRound(); // ended, not finalized
        auction.finalize(1);
        _open(auction);
        assertEq(auction.currentAuctionId(), 2);
    }

    function test_openRound_takesScheduledTerms() public {
        LiquidityMiningAuction.Terms memory t = LiquidityMiningAuction.Terms(warp, alice, 4000, keccak256("p2"));
        auction.scheduleTerms(t);
        _endRound(auction, 1);
        auction.finalize(1);
        _open(auction);
        (, address feeTo, uint16 bps,) = auction.auctionTerms(2);
        assertEq(feeTo, alice);
        assertEq(bps, 4000);
        (, address feeTo1, uint16 bps1,) = auction.auctionTerms(1);
        assertEq(feeTo1, address(this));
        assertEq(bps1, 10000);
    }

    /* ---------------------------------------------------------- no round */

    function test_noRound_depositAndFinalizeRefused() public {
        LiquidityMiningAuction a = _fresh();
        a.setRoundKeeper(keeper);
        a.setPaused(false);
        pndc.mint(alice, ONE_T);
        vm.startPrank(alice);
        pndc.approve(address(a), type(uint256).max);
        vm.expectRevert("wrong auction");
        a.deposit(0, ONE_T, block.timestamp + 300);
        vm.expectRevert("wrong auction");
        a.deposit(1, ONE_T, block.timestamp + 300);
        vm.stopPrank();
        vm.expectRevert("wrong auction");
        a.finalize(0);
        vm.prank(keeper);
        vm.expectRevert("wrong auction");
        a.closeRound(0);
        assertEq(a.timeRemaining(), 0);
    }

    function test_betweenRounds_depositRefused() public {
        _endRound(auction, 1);
        auction.finalize(1);
        vm.prank(alice);
        vm.expectRevert("auction ended");
        auction.deposit(1, ONE_T, block.timestamp + 300);
        vm.prank(alice);
        vm.expectRevert("wrong auction");
        auction.deposit(2, ONE_T, block.timestamp + 300);
    }

    /* ------------------------------------------------------ open-ended */

    function test_openRound_neverEndsWithoutKeeper_bidsStayWithdrawable() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 2 * ONE_T);
        vm.warp(block.timestamp + 3650 days); // the keeper never closes: no maximum
        vm.expectRevert("not ended");
        auction.finalize(1);
        assertEq(auction.timeRemaining(), auction.OPEN_ENDED());
        // Bidding is still open, and every bid can still leave.
        _deposit(carol, ONE_T);
        uint256 before = pndc.balanceOf(bob);
        vm.prank(bob);
        auction.exit();
        assertEq(pndc.balanceOf(bob), before + 2 * ONE_T);
        vm.prank(alice);
        auction.exit();
        vm.prank(carol);
        auction.exit();
        assertEq(auction.totalEscrowed(), 0);
    }

    function test_openRound_bidsNeverExtend() public {
        _deposit(alice, ONE_T);
        vm.warp(block.timestamp + 1 days);
        _deposit(bob, 2 * ONE_T);
        assertEq(auction.getAuction(1).expiresAt, auction.OPEN_ENDED());
        assertEq(auction.hardCloseAt(1), auction.OPEN_ENDED());
    }

    /* ---------------------------------------------------------- closing */

    function test_closeRound_setsWindowAndLocksExitsAtOnce() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 2 * ONE_T);
        vm.warp(block.timestamp + 69 minutes);
        uint256 t = block.timestamp;
        vm.expectEmit(true, false, false, true, address(auction));
        emit RoundClosing(1, t + 5 minutes, t + 15 minutes);
        _close(auction, 1);
        assertEq(auction.getAuction(1).expiresAt, t + 5 minutes);
        assertEq(auction.hardCloseAt(1), t + 15 minutes);
        assertEq(auction.timeRemaining(), 5 minutes);
        vm.prank(alice);
        vm.expectRevert("exit locked");
        auction.exit();
        vm.warp(t + 5 minutes - 1);
        vm.prank(alice);
        vm.expectRevert("exit locked");
        auction.exit();
        // Bids still go in while closing.
        _deposit(carol, 3 * ONE_T);
    }

    function test_closeRound_onceOnly_wrongIdRefused() public {
        vm.prank(keeper);
        vm.expectRevert("wrong auction");
        auction.closeRound(2);
        _close(auction, 1);
        vm.prank(keeper);
        vm.expectRevert("not open");
        auction.closeRound(1); // cannot move the end again
        vm.warp(auction.getAuction(1).expiresAt);
        auction.finalize(1);
        vm.prank(keeper);
        vm.expectRevert("not open");
        auction.closeRound(1);
    }

    function test_closeRound_refusedWhilePaused() public {
        auction.setPaused(true);
        vm.prank(keeper);
        vm.expectRevert("paused");
        auction.closeRound(1);
    }

    function test_lateBidExtendsByTwoMinutes_cappedAtCloseWindowPlusTen() public {
        _deposit(alice, ONE_T);
        uint256 t = block.timestamp;
        _close(auction, 1); // ends t+5m, hard close t+15m
        vm.warp(t + 3 minutes); // exactly 2 minutes left: no extension
        _deposit(bob, 2 * ONE_T);
        assertEq(auction.getAuction(1).expiresAt, t + 5 minutes);
        vm.warp(t + 4 minutes); // 1 minute left: extends to now + 2m
        _deposit(alice, ONE_T);
        assertEq(auction.getAuction(1).expiresAt, t + 6 minutes);
        // Keep bidding in the last seconds: never past the cap.
        for (uint256 i; i < 20; ++i) {
            uint256 end = auction.getAuction(1).expiresAt;
            if (end == t + 15 minutes) break;
            vm.warp(end - 1);
            _deposit(i % 2 == 0 ? bob : carol, ONE_T);
            assertLe(auction.getAuction(1).expiresAt, t + 15 minutes);
        }
        assertEq(auction.getAuction(1).expiresAt, t + 15 minutes);
        vm.warp(t + 15 minutes);
        vm.prank(alice);
        vm.expectRevert("auction ended");
        auction.deposit(1, ONE_T, block.timestamp + 300);
        auction.finalize(1);
    }

    /* ------------------------------------------------------------ pause */

    function test_pauseDuringOpenRound_keepsOpenEnded() public {
        _deposit(alice, ONE_T);
        vm.warp(block.timestamp + 1 hours);
        auction.setPaused(true);
        // Exits still work while paused in an open round (no end, so no lock).
        vm.warp(block.timestamp + 2 days);
        auction.setPaused(false);
        assertEq(auction.getAuction(1).expiresAt, auction.OPEN_ENDED());
        assertEq(auction.hardCloseAt(1), auction.OPEN_ENDED());
        vm.prank(alice);
        auction.exit();
    }

    function test_exitWhilePausedInOpenRound() public {
        _deposit(alice, ONE_T);
        auction.setPaused(true);
        vm.warp(block.timestamp + 40 days);
        uint256 before = pndc.balanceOf(alice);
        vm.prank(alice);
        auction.exit();
        assertEq(pndc.balanceOf(alice), before + ONE_T);
    }

    function test_pauseDuringClosing_creditsTime() public {
        _deposit(alice, ONE_T);
        uint256 t = block.timestamp;
        _close(auction, 1); // ends t+5m, cap t+15m
        vm.warp(t + 2 minutes);
        auction.setPaused(true);
        vm.warp(t + 2 minutes + 3 hours);
        auction.setPaused(false);
        assertEq(auction.getAuction(1).expiresAt, t + 5 minutes + 3 hours);
        assertEq(auction.hardCloseAt(1), t + 15 minutes + 3 hours);
        // Still 3 minutes left: still exit locked, still biddable.
        vm.prank(alice);
        vm.expectRevert("exit locked");
        auction.exit();
        _deposit(bob, 2 * ONE_T);
        vm.warp(auction.getAuction(1).expiresAt);
        auction.finalize(1);
        assertEq(auction.getAuction(1).winner, bob);
    }

    function test_pausedLaunchDoesNotOpen() public {
        LiquidityMiningAuction a = _fresh();
        a.setRoundKeeper(keeper);
        a.setPaused(false);
        assertTrue(a.hasLaunched());
        assertEq(a.currentAuctionId(), 0);
        a.setPaused(true);
        vm.warp(block.timestamp + 1 days);
        a.setPaused(false); // unpause with no round: nothing to credit, no revert
        assertEq(a.currentAuctionId(), 0);
    }

    /* ------------------------------------------------------- full cycle */

    function test_threeSpawnRounds() public {
        pndc.mint(bob, 6 * ONE_T); // three winning 2T bids
        for (uint256 id = 1; id <= 3; ++id) {
            if (id > 1) _open(auction);
            assertEq(auction.currentAuctionId(), id);
            vm.prank(alice);
            auction.deposit(id, ONE_T, block.timestamp + 300);
            vm.prank(bob);
            auction.deposit(id, 2 * ONE_T, block.timestamp + 300);
            vm.warp(block.timestamp + 64 minutes);
            _endRound(auction, id); // the auction ends with the 69-minute spawn round
            auction.finalize(id);
            assertEq(auction.getAuction(id).winner, bob);
            auction.sendToWarp(id);
            vm.prank(alice);
            auction.exitAuction(id);
        }
        assertEq(auction.totalEscrowed(), 0);
    }
}
