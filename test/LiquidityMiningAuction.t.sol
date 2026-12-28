// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {LiquidityMiningAuction, IERC20} from "../contracts/LiquidityMiningAuction.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {ReentrantToken, IAuction} from "../contracts/mocks/ReentrantToken.sol";
import {MockWarpSink} from "../contracts/mocks/MockWarpSink.sol";

contract AuctionTest is Test {
    LiquidityMiningAuction internal auction;
    MockERC20 internal pndc;
    MockERC20 internal fee;

    address internal warp = address(new MockWarpSink());
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    /// @dev The hub's Ethereum key: opens a round on spawn open, closes it on spawn end.
    address internal keeper = makeAddr("keeper");

    uint256 internal constant ONE_T = 1_000_000_000_000 ether; // 1e30

    event Deposited(uint256 indexed auctionId, address indexed participant, uint256 amount, uint256 total);
    event AuctionFinalized(uint256 indexed auctionId, address indexed winner, uint256 winningBid);
    event SentToWarp(uint256 indexed auctionId, uint256 amount, address warpDeposit);

    function setUp() public virtual {
        pndc = new MockERC20("Pond Coin", "PNDC");
        fee = new MockERC20("Fee Reward", "FEE");
        auction = new LiquidityMiningAuction(address(pndc), address(fee), _terms(warp), address(this));
        _launch(auction);
        _fund(alice, 5 * ONE_T);
        _fund(bob, 5 * ONE_T);
        _fund(carol, 5 * ONE_T);
    }

    function _fund(address who, uint256 amount) internal {
        pndc.mint(who, amount);
        vm.prank(who);
        pndc.approve(address(auction), type(uint256).max);
    }

    /* ------------------------------------------------------------ unit */

    function test_openRoundIsOpenEnded() public view {
        assertEq(auction.VERSION(), 4);
        assertEq(auction.currentAuctionId(), 1);
        LiquidityMiningAuction.Auction memory a = auction.getAuction(1);
        assertEq(a.startAt, block.timestamp);
        assertEq(a.expiresAt, auction.OPEN_ENDED());
        assertEq(auction.hardCloseAt(1), auction.OPEN_ENDED());
        assertEq(auction.timeRemaining(), auction.OPEN_ENDED());
        assertEq(auction.MIN_BID(), ONE_T);
        assertEq(auction.roundKeeper(), keeper);
    }

    function test_rejectsBelowMinimum() public {
        vm.prank(alice);
        vm.expectRevert("below 1T minimum");
        auction.deposit(1, ONE_T - 1, block.timestamp + 300);
    }

    function test_depositAtMinimum() public {
        vm.expectEmit(true, true, false, true, address(auction));
        emit Deposited(1, alice, ONE_T, ONE_T);
        vm.prank(alice);
        auction.deposit(1, ONE_T, block.timestamp + 300);
        assertEq(auction.getPosition(1, alice), ONE_T);
        assertEq(auction.participantCount(1), 1);
        assertEq(pndc.balanceOf(address(auction)), ONE_T);
    }

    function test_topUpKeepsSingleParticipant() public {
        vm.startPrank(alice);
        auction.deposit(1, ONE_T, block.timestamp + 300);
        auction.deposit(1, ONE_T / 2, block.timestamp + 300);
        vm.stopPrank();
        assertEq(auction.getPosition(1, alice), ONE_T + ONE_T / 2);
        assertEq(auction.participantCount(1), 1);
    }

    function test_highestWinsAtFinalize() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 3 * ONE_T); // highest
        _deposit(carol, 2 * ONE_T);

        _endRound(auction, 1);
        vm.expectEmit(true, true, false, true, address(auction));
        emit AuctionFinalized(1, bob, 3 * ONE_T);
        auction.finalize(1);

        LiquidityMiningAuction.Auction memory a = auction.getAuction(1);
        assertTrue(a.finalized);
        assertEq(a.winner, bob);
        assertEq(a.winningBid, 3 * ONE_T);
        assertEq(auction.currentAuctionId(), 1); // the next round waits for the next spawn round
        assertEq(auction.timeRemaining(), 0);
        _open(auction);
        assertEq(auction.currentAuctionId(), 2);
    }

    function test_exitRefundsAndRemovesParticipant() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 2 * ONE_T);
        uint256 before = pndc.balanceOf(alice);

        vm.prank(alice);
        auction.exit();
        assertEq(pndc.balanceOf(alice), before + ONE_T);
        assertEq(auction.getPosition(1, alice), 0);
        assertEq(auction.participantCount(1), 1); // swap-pop kept bob consistent

        // bob still exits cleanly (index integrity after swap-pop)
        vm.prank(bob);
        auction.exit();
        assertEq(auction.participantCount(1), 0);
    }

    function test_blocksDepositAfterExpiry() public {
        _endRound(auction, 1);
        vm.prank(alice);
        vm.expectRevert("auction ended");
        auction.deposit(1, ONE_T, block.timestamp + 300);
    }

    function test_loserExitsWinnerLocked() public {
        _deposit(alice, ONE_T); // loser
        _deposit(bob, 3 * ONE_T); // winner
        _endRound(auction, 1);
        auction.finalize(1);

        uint256 before = pndc.balanceOf(alice);
        vm.prank(alice);
        auction.exitAuction(1);
        assertEq(pndc.balanceOf(alice), before + ONE_T);

        vm.prank(bob);
        vm.expectRevert("winner locked");
        auction.exitAuction(1);
    }

    function test_sendToWarpOnce() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 3 * ONE_T);
        _endRound(auction, 1);
        auction.finalize(1);

        uint256 before = pndc.balanceOf(warp);
        vm.expectEmit(true, false, false, true, address(auction));
        emit SentToWarp(1, 3 * ONE_T, warp);
        auction.sendToWarp(1);
        assertEq(pndc.balanceOf(warp), before + 3 * ONE_T);

        vm.expectRevert("already sent");
        auction.sendToWarp(1);
    }

    function test_feeRewardShare_winnerClaims() public {
        _deposit(alice, ONE_T);
        _deposit(bob, 3 * ONE_T); // winner
        _endRound(auction, 1);
        auction.finalize(1);
        auction.sendToWarp(1); // fees are only funded for a bridged lot

        // POW-mining fees accrue into the auction's vault
        uint256 feeAmt = 5 ether;
        fee.mint(address(this), feeAmt);
        fee.approve(address(auction), feeAmt);
        auction.depositFee(1, feeAmt);
        assertEq(auction.getFeeVault(1).funded, feeAmt);

        vm.prank(alice); // loser
        vm.expectRevert("only winner");
        auction.claimFee(1);

        uint256 before = fee.balanceOf(bob);
        vm.prank(bob);
        auction.claimFee(1);
        assertEq(fee.balanceOf(bob), before + feeAmt);

        vm.prank(bob);
        vm.expectRevert("nothing to claim");
        auction.claimFee(1);
    }

    function test_depositFeeRequiresFinalized() public {
        _deposit(alice, ONE_T);
        fee.mint(address(this), 1 ether);
        fee.approve(address(auction), 1 ether);
        vm.expectRevert("not finalized");
        auction.depositFee(1, 1 ether);
    }

    function test_finalizeBeforeExpiryReverts() public {
        _deposit(alice, ONE_T);
        vm.expectRevert("not ended");
        auction.finalize(1);
    }

    /* --------------------------------------------------- access control */

    function test_onlyOwnerGuards() public {
        vm.startPrank(alice);
        vm.expectRevert("not owner");
        auction.scheduleTerms(_terms(alice));
        vm.expectRevert("not owner");
        auction.setPaused(true);
        vm.expectRevert("not owner");
        auction.transferOwnership(alice);
        vm.expectRevert("not owner");
        auction.recoverSurplus(IERC20(address(pndc)), alice, 1);
        vm.stopPrank();
    }

    function test_pauseBlocksDeposits() public {
        auction.setPaused(true); // test contract is owner
        vm.prank(alice);
        vm.expectRevert("paused");
        auction.deposit(1, ONE_T, block.timestamp + 300);
    }

    /* ----------------------------------------------------- reentrancy */

    function test_reentrancyGuardBlocksExitReenter() public {
        ReentrantToken evil = new ReentrantToken();
        LiquidityMiningAuction a2 = new LiquidityMiningAuction(address(evil), address(fee), _terms(warp), address(this));
        _launch(a2);
        evil.mint(alice, 3 * ONE_T);
        vm.prank(alice);
        evil.approve(address(a2), type(uint256).max);
        vm.prank(alice);
        a2.deposit(1, 3 * ONE_T, block.timestamp + 300);

        // arm the token to re-enter exit() during the refund transfer
        evil.setAttack(IAuction(address(a2)), true, 0);
        vm.prank(alice);
        vm.expectRevert("reentrant");
        a2.exit();
    }

    /* ---------------------------------------------------------- fuzz */

    function test_depositRoundsDownToNearestBillion() public {
        uint256 oneBil = auction.ONE_BILLION();
        uint256 requested = ONE_T + oneBil + oneBil / 2; // extra half-billion is dropped
        uint256 expected = ONE_T + oneBil;
        uint256 before = pndc.balanceOf(alice);

        vm.prank(alice);
        auction.deposit(1, requested, block.timestamp + 300);

        assertEq(auction.getPosition(1, alice), expected);
        assertEq(pndc.balanceOf(alice), before - expected); // dust never pulled
        assertEq(pndc.balanceOf(address(auction)), expected);
    }

    function testFuzz_depositMinimumBoundary(uint256 amt) public {
        uint256 oneBil = auction.ONE_BILLION();
        amt = bound(amt, 1, 1e34);
        uint256 rounded = amt - (amt % oneBil);
        pndc.mint(alice, amt);
        vm.startPrank(alice);
        pndc.approve(address(auction), type(uint256).max);
        if (rounded == 0) {
            vm.expectRevert("amount zero");
            auction.deposit(1, amt, block.timestamp + 300);
        } else if (rounded < ONE_T) {
            vm.expectRevert("below 1T minimum");
            auction.deposit(1, amt, block.timestamp + 300);
        } else {
            auction.deposit(1, amt, block.timestamp + 300);
            assertEq(auction.getPosition(1, alice), rounded);
        }
        vm.stopPrank();
    }

    function testFuzz_exitRefundsExact(uint256 amt) public {
        amt = bound(amt, ONE_T, 5 * ONE_T);
        amt = amt - (amt % auction.ONE_BILLION()); // whole billions
        _deposit(alice, amt);
        uint256 before = pndc.balanceOf(alice);
        vm.prank(alice);
        auction.exit();
        assertEq(pndc.balanceOf(alice), before + amt);
        assertEq(auction.getPosition(1, alice), 0);
    }

    function _terms(address sink) internal view returns (LiquidityMiningAuction.Terms memory) {
        return LiquidityMiningAuction.Terms(sink, address(this), 10000, keccak256("test-policy"));
    }

    /* -------------------------------------------------------- helpers */

    /// @dev Launch (unpause) with the keeper set, and open round 1 as the first spawn round does.
    function _launch(LiquidityMiningAuction a) internal {
        a.setRoundKeeper(keeper);
        a.setPaused(false);
        _open(a);
    }
    function _open(LiquidityMiningAuction a) internal {
        vm.prank(keeper);
        a.openRound();
    }
    function _close(LiquidityMiningAuction a, uint256 id) internal {
        vm.prank(keeper);
        a.closeRound(id);
    }
    /// @dev The spawn round ended: close, then move to the end of the closing window.
    function _endRound(LiquidityMiningAuction a, uint256 id) internal {
        _close(a, id);
        vm.warp(a.getAuction(id).expiresAt);
    }

    function _deposit(address who, uint256 amt) internal {
        vm.prank(who);
        auction.deposit(1, amt, block.timestamp + 300);
    }
}
