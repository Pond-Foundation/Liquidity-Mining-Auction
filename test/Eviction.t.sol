// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test} from "forge-std/Test.sol";
import {AuctionTest} from "./LiquidityMiningAuction.t.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockWarpSink} from "../contracts/mocks/MockWarpSink.sol";
import {IERC20 as IERC20Like} from "../contracts/LiquidityMiningAuction.sol";

/// Same contract with a 3-slot cap so eviction paths are cheap to exercise.
contract SmallCapAuction is LiquidityMiningAuction {
    constructor(address pndc, address fee, Terms memory t, address owner_) LiquidityMiningAuction(pndc, fee, t, owner_) {}
    function _maxParticipants() internal pure override returns (uint256) { return 3; }
}

contract EvictionTest is AuctionTest {
    SmallCapAuction internal small;
    address internal dave = makeAddr("dave");
    address internal erin = makeAddr("erin");
    uint256 internal constant B = 1_000_000_000 ether;

    event BidEvicted(uint256 indexed auctionId, address indexed bidder, uint256 amount, address indexed by);

    function setUp() public override {
        super.setUp();
        small = new SmallCapAuction(address(pndc), address(fee), _terms(warp), address(this));
        _launch(small);
        address[5] memory who = [alice, bob, carol, dave, erin];
        for (uint256 i; i < who.length; ++i) {
            pndc.mint(who[i], 10 * ONE_T);
            vm.prank(who[i]); pndc.approve(address(small), type(uint256).max);
        }
    }

    function _bid(address who, uint256 amt) internal { vm.prank(who); small.deposit(1, amt, block.timestamp + 300); }

    function _fill() internal { _bid(alice, 3 * ONE_T); _bid(bob, ONE_T); _bid(carol, ONE_T); }

    function test_fullRoundRejectsBidNotAboveSmallest() public {
        _fill();
        vm.prank(dave); vm.expectRevert("bid below smallest"); small.deposit(1, ONE_T, block.timestamp + 300);
        assertEq(small.participantCount(1), 3);
    }

    function test_outbidEvictsSmallestLatestOnTieWithPullRefund() public {
        _fill(); // bob and carol tie at 1T; carol bid later and loses ties, so she is evicted
        uint256 escrow = small.totalEscrowed(); uint256 bal = pndc.balanceOf(address(small));
        vm.expectEmit(true, true, true, true, address(small));
        emit BidEvicted(1, carol, ONE_T, dave);
        _bid(dave, ONE_T + B);
        assertEq(small.participantCount(1), 3);
        assertEq(small.getPosition(1, carol), 0);
        assertEq(small.refunds(carol), ONE_T);
        assertEq(small.totalEscrowed(), escrow + ONE_T + B); // refund still reserved
        assertEq(pndc.balanceOf(address(small)), bal + ONE_T + B);
        vm.prank(carol); vm.expectRevert("no position"); small.exit();
        uint256 before = pndc.balanceOf(carol);
        vm.prank(carol); small.withdrawRefund();
        assertEq(pndc.balanceOf(carol), before + ONE_T);
        assertEq(small.totalEscrowed(), escrow + B);
        vm.prank(carol); vm.expectRevert("nothing to withdraw"); small.withdrawRefund();
    }

    function test_evictedBidderCanReenterWithHigherBid() public {
        _fill();
        _bid(dave, ONE_T + B); // evicts carol
        _bid(carol, ONE_T + 2 * B); // evicts bob (now the smallest)
        assertEq(small.refunds(bob), ONE_T);
        assertEq(small.getPosition(1, carol), ONE_T + 2 * B);
        _endRound(small, 1); small.finalize(1);
        assertEq(small.getAuction(1).winner, alice);
    }

    function test_leaderIsNeverEvicted() public {
        _bid(alice, ONE_T); _bid(bob, ONE_T); _bid(carol, ONE_T); // alice leads on the tie
        _bid(dave, ONE_T + B); _bid(erin, ONE_T + 2 * B);
        assertEq(small.getPosition(1, alice), ONE_T); // bob and carol went first
        assertEq(small.refunds(carol), ONE_T); assertEq(small.refunds(bob), ONE_T);
        _endRound(small, 1); small.finalize(1);
        assertEq(small.getAuction(1).winner, erin);
    }

    function test_topUpInFullRoundNeedsNoSlot() public {
        _fill();
        _bid(bob, B);
        assertEq(small.getPosition(1, bob), ONE_T + B);
        assertEq(small.participantCount(1), 3);
        assertEq(small.refunds(carol), 0);
    }

    function test_evictionInsideExitLockKeepsSoftCloseAndLock() public {
        _fill();
        _close(small, 1);
        uint256 end = small.getAuction(1).expiresAt;
        vm.warp(end - 1 minutes);
        _bid(dave, ONE_T + B); // evicts carol and extends the end
        assertEq(small.getAuction(1).expiresAt, block.timestamp + 2 minutes);
        vm.prank(dave); vm.expectRevert("exit locked"); small.exit();
        vm.prank(carol); small.withdrawRefund(); // evicted funds are never locked
        assertEq(small.refunds(carol), 0);
    }

    function test_withdrawRefundWorksWhilePaused() public {
        _fill(); _bid(dave, ONE_T + B);
        small.setPaused(true);
        vm.prank(carol); small.withdrawRefund();
        assertEq(small.refunds(carol), 0);
    }

    function test_ownerCannotRecoverRefunds() public {
        _fill(); _bid(dave, ONE_T + B);
        pndc.mint(address(small), 5); // true surplus is recoverable, refunds are not
        small.recoverSurplus(small.auctionToken(), bob, 5);
        IERC20Like token = small.auctionToken();
        vm.expectRevert("reserved funds");
        small.recoverSurplus(token, bob, 1);
    }

    /// PoC regression: a griefer fills all 256 real slots with minimum bids. A real bidder still
    /// gets in by outbidding the smallest; gas stays bounded.
    function test_poc_slotSquattingCannotLockOutRealBidders() public {
        uint256 cap = auction.MAX_PARTICIPANTS();
        for (uint256 i; i < cap; ++i) {
            address g = address(uint160(0xB000 + i));
            pndc.mint(g, ONE_T);
            vm.startPrank(g); pndc.approve(address(auction), ONE_T); auction.deposit(1, ONE_T, block.timestamp + 300); vm.stopPrank();
        }
        vm.prank(alice); vm.expectRevert("bid below smallest"); auction.deposit(1, ONE_T, block.timestamp + 300);
        uint256 g0 = gasleft();
        vm.prank(alice); auction.deposit(1, ONE_T + B, block.timestamp + 300);
        uint256 used = g0 - gasleft();
        emit log_named_uint("full-round eviction deposit gas", used);
        assertLt(used, 2_500_000); // one bounded pass over 256 slots (~2.15M measured)
        assertEq(auction.participantCount(1), cap);
        assertEq(auction.refunds(address(uint160(0xB000 + cap - 1))), ONE_T); // latest squatter evicted
        _endRound(auction, 1);
        uint256 g1 = gasleft(); auction.finalize(1);
        assertLt(g1 - gasleft(), 5_000_000);
        assertEq(auction.getAuction(1).winner, alice);
    }

    function testFuzz_evictionConservesEscrow(uint256[8] memory seeds) public {
        address[5] memory who = [alice, bob, carol, dave, erin];
        for (uint256 k; k < seeds.length; ++k) {
            address w = who[seeds[k] % 5];
            uint256 amt = ONE_T + (seeds[k] % 50) * B;
            vm.prank(w);
            try small.deposit(1, amt, block.timestamp + 300) {} catch {}
            assertLe(small.participantCount(1), 3);
        }
        (address[] memory ps, uint256[] memory amts) = small.getParticipants(1);
        uint256 sum;
        for (uint256 i; i < ps.length; ++i) sum += amts[i];
        for (uint256 i; i < who.length; ++i) sum += small.refunds(who[i]);
        assertEq(sum, small.totalEscrowed());
        assertEq(pndc.balanceOf(address(small)), small.totalEscrowed());
    }
}

/// Random deposit / exit / withdraw / settle sequences over a 3-slot round with 6 bidders.
contract EvictionHandler is Test {
    SmallCapAuction public auction;
    MockERC20 public pndc;
    address[] public actors;
    uint256 public ghostEscrowed;
    uint256 constant ONE_T = 1_000_000_000_000 ether;
    uint256 constant B = 1_000_000_000 ether;

    constructor(SmallCapAuction a, MockERC20 p) {
        auction = a; pndc = p;
        for (uint256 i; i < 6; ++i) actors.push(makeAddr(string(abi.encodePacked("ev", i))));
    }
    function actorCount() external view returns (uint256) { return actors.length; }

    function deposit(uint256 actorSeed, uint256 amtSeed) external {
        address who = actors[actorSeed % actors.length];
        uint256 id = auction.currentAuctionId();
        if (block.timestamp >= auction.getAuction(id).expiresAt) return;
        uint256 amt = ONE_T + (amtSeed % 100) * B;
        pndc.mint(who, amt);
        vm.startPrank(who);
        pndc.approve(address(auction), type(uint256).max);
        try auction.deposit(id, amt, block.timestamp + 300) { ghostEscrowed += amt; } catch {}
        vm.stopPrank();
    }
    function exit(uint256 actorSeed) external {
        address who = actors[actorSeed % actors.length];
        uint256 pos = auction.getPosition(auction.currentAuctionId(), who);
        vm.prank(who);
        try auction.exit() { ghostEscrowed -= pos; } catch {}
    }
    function withdraw(uint256 actorSeed) external {
        address who = actors[actorSeed % actors.length];
        uint256 r = auction.refunds(who);
        vm.prank(who);
        try auction.withdrawRefund() { ghostEscrowed -= r; } catch {}
    }
    function warpTime(uint256 secs) external { vm.warp(block.timestamp + (secs % 2 hours)); }
    /// The handler is the round keeper: spawn rounds open and close at random.
    function open() external { try auction.openRound() {} catch {} }
    function close() external { try auction.closeRound(auction.currentAuctionId()) {} catch {} }
    function settle() external {
        uint256 id = auction.currentAuctionId();
        if (block.timestamp < auction.getAuction(id).expiresAt) return;
        try auction.finalize(id) {} catch {}
    }
}

contract EvictionInvariantTest is Test {
    SmallCapAuction internal auction;
    MockERC20 internal pndc;
    EvictionHandler internal handler;

    function setUp() public {
        pndc = new MockERC20("Pond Coin", "PNDC");
        MockERC20 feeTok = new MockERC20("Fee", "FEE");
        auction = new SmallCapAuction(address(pndc), address(feeTok),
            LiquidityMiningAuction.Terms(address(new MockWarpSink()), address(this), 10000, keccak256("p")), address(this));
        auction.setPaused(false);
        handler = new EvictionHandler(auction, pndc);
        auction.setRoundKeeper(address(handler));
        handler.open();
        targetContract(address(handler));
    }

    /// Every PNDC the auction holds is owed to someone: escrowed bids plus pull refunds.
    function invariant_balanceEqualsEscrowIncludingRefunds() public view {
        assertEq(pndc.balanceOf(address(auction)), handler.ghostEscrowed());
        assertEq(pndc.balanceOf(address(auction)), auction.totalEscrowed());
    }

    /// The live round never exceeds its slot cap.
    function invariant_slotCapHolds() public view {
        assertLe(auction.participantCount(auction.currentAuctionId()), 3);
    }

    /// Positions of all rounds plus refunds account for the whole escrow.
    function invariant_positionsPlusRefundsEqualEscrow() public view {
        uint256 sum;
        for (uint256 id = 1; id <= auction.currentAuctionId(); ++id) {
            (, uint256[] memory amts) = auction.getParticipants(id);
            for (uint256 i; i < amts.length; ++i) sum += amts[i];
        }
        for (uint256 i; i < handler.actorCount(); ++i) sum += auction.refunds(handler.actors(i));
        assertEq(sum, auction.totalEscrowed());
    }
}
