// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test} from "forge-std/Test.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {WarpRouter, IWarpRouter} from "../contracts/WarpRouter.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockPondWarp, MockDeBridgeGate} from "../contracts/mocks/MockBridge.sol";

contract WarpRouterTest is Test {
    uint256 internal constant ONE_T = 1_000_000_000_000 ether;
    bytes32 internal constant RECEIVER = keccak256("dedicated-test-receiver");
    bytes32 internal constant RECEIVER_2 = keccak256("rotated-test-receiver");
    MockERC20 internal pndc; MockERC20 internal fee;
    MockPondWarp internal wrapper; MockDeBridgeGate internal gate;
    WarpRouter internal router; LiquidityMiningAuction internal auction;
    address internal alice = makeAddr("alice"); address internal bob = makeAddr("bob");
    address internal multisig = makeAddr("multisig");
    address internal keeper = makeAddr("keeper");

    event Bridged(uint256 indexed auctionId, uint256 pndcIn, uint256 wpondOut, bytes32 indexed submissionId, bytes32 solanaReceiver);

    function setUp() public {
        pndc = new MockERC20("Pond Coin", "PNDC"); fee = new MockERC20("Fee", "FEE");
        wrapper = new MockPondWarp(pndc); gate = new MockDeBridgeGate();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        router = new WarpRouter(predicted, address(wrapper), address(gate), RECEIVER, multisig);
        auction = new LiquidityMiningAuction(address(pndc), address(fee),
            LiquidityMiningAuction.Terms(address(router), multisig, 10000, keccak256("p")), multisig);
        assertEq(address(auction), predicted);
        wrapper.setSolver(address(router), true);
        vm.prank(multisig); auction.setRoundKeeper(keeper);
        vm.prank(multisig); auction.setPaused(false);
        vm.deal(alice, 1 ether); vm.deal(bob, 1 ether);
    }

    /// Open the next round (a spawn round) when none is live.
    function _live() internal returns (uint256 id) {
        id = auction.currentAuctionId();
        if (id == 0 || auction.getAuction(id).finalized) { vm.prank(keeper); auction.openRound(); id = auction.currentAuctionId(); }
    }
    function _settle(uint256 id) internal {
        vm.prank(keeper); auction.closeRound(id);
        vm.warp(auction.getAuction(id).expiresAt); auction.finalize(id);
    }
    function _win(address who, uint256 amt) internal returns (uint256 id) {
        id = _live();
        pndc.mint(who, amt);
        vm.startPrank(who); pndc.approve(address(auction), amt); auction.deposit(id, amt, block.timestamp + 300); vm.stopPrank();
        _settle(id);
    }

    function test_interfaceAndConfig() public view {
        IWarpRouter r = IWarpRouter(address(router));
        assertEq(r.solanaReceiver(), RECEIVER);
        assertEq(r.quoteFee(), 0.001 ether);
        assertEq(router.auction(), address(auction));
        assertEq(address(router.pndc()), address(pndc));
        assertEq(auction.warpSink(), address(router));
        assertEq(auction.owner(), multisig);
    }

    function test_fullFlowBridgesExactlyOnce() public {
        uint256 id = _win(alice, 2 * ONE_T);
        auction.sendToWarp(id);
        assertEq(router.pending(id), 2 * ONE_T);
        assertEq(pndc.balanceOf(address(router)), 2 * ONE_T);

        uint256 bobBefore = bob.balance;
        vm.recordLogs();
        vm.prank(bob);
        bytes32 sid = router.bridge{value: 0.5 ether}(id);
        assertTrue(sid != bytes32(0));
        assertEq(bob.balance, bobBefore - 0.001 ether, "excess refunded");
        assertEq(router.bridged(id), sid);
        assertEq(router.pending(id), 0);
        assertEq(wrapper.balanceOf(address(gate)), 2 * ONE_T / 1e15);
        assertEq(wrapper.balanceOf(address(router)), 0);
        assertEq(pndc.balanceOf(address(router)), 0);
        assertEq(address(router).balance, 0);

        vm.prank(bob); vm.expectRevert("nothing pending"); router.bridge{value: 0.001 ether}(id);
    }

    function test_bridgeEmitsPinnedReceiver() public {
        uint256 id = _win(alice, ONE_T);
        auction.sendToWarp(id);
        vm.expectEmit(true, false, true, false, address(router));
        emit Bridged(id, ONE_T, ONE_T / 1e15, bytes32(0), RECEIVER);
        router.bridge{value: 0.001 ether}(id);
    }

    function test_onlyAuctionCanNotify() public {
        pndc.mint(address(router), ONE_T);
        vm.prank(alice); vm.expectRevert("only auction"); router.notifyWarp(1, ONE_T);
    }

    function test_notifyRequiresBalanceDelta() public {
        vm.prank(address(auction)); vm.expectRevert("amount not received"); router.notifyWarp(7, ONE_T);
    }

    function test_notifyRejectsDustAndDuplicates() public {
        pndc.mint(address(router), 3 * ONE_T);
        vm.startPrank(address(auction));
        vm.expectRevert("dust amount"); router.notifyWarp(7, ONE_T + 1);
        vm.expectRevert("dust amount"); router.notifyWarp(7, 1e15 - 1);
        router.notifyWarp(7, ONE_T);
        vm.expectRevert("already notified"); router.notifyWarp(7, ONE_T);
        // a second lot cannot reuse the first lot's balance
        router.notifyWarp(8, 2 * ONE_T);
        vm.expectRevert("amount not received"); router.notifyWarp(9, 1e15);
        vm.stopPrank();
        assertEq(router.totalPending(), 3 * ONE_T);
    }

    function test_feeTooLowReverts() public {
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        vm.expectRevert("fee too low"); router.bridge{value: 0.001 ether - 1}(id);
    }

    function test_quoteFeeUsesChainFeeAndDiscount() public {
        gate.setFees(0.001 ether, 0.004 ether, true, 2500);
        assertEq(router.quoteFee(), 0.003 ether);
        gate.setFees(0.002 ether, 0, true, 0);
        assertEq(router.quoteFee(), 0.002 ether);
        gate.setFees(0.002 ether, 0, false, 0);
        vm.expectRevert("solana not supported"); router.quoteFee();
    }

    function test_noSolverMeansNoBridgeButReclaimToWinner() public {
        wrapper.setSolver(address(router), false);
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        vm.expectRevert("not solver"); router.bridge{value: 0.001 ether}(id);
        vm.expectRevert("too early"); router.reclaim(id);
        vm.warp(block.timestamp + 30 days);
        vm.prank(bob); router.reclaim(id); // anyone can trigger; funds only go to the winner
        assertEq(pndc.balanceOf(alice), ONE_T);
        assertEq(pndc.balanceOf(bob), 0);
        vm.expectRevert("nothing pending"); router.bridge{value: 0.001 ether}(id);
        vm.expectRevert("nothing pending"); router.reclaim(id);
    }

    function test_feeFundingFollowsRealRouterState() public {
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        fee.mint(address(this), 2 ether); fee.approve(address(auction), 2 ether);
        vm.expectRevert("not bridged"); auction.depositFee(id, 1 ether);
        router.bridge{value: 0.001 ether}(id);
        auction.depositFee(id, 1 ether);
        assertEq(auction.getFeeVault(id).funded, 1 ether);
        // a lot the router reclaims was never bridged, so it can never be funded
        uint256 id2 = _win(bob, ONE_T); auction.sendToWarp(id2);
        vm.warp(block.timestamp + 30 days); router.reclaim(id2);
        vm.expectRevert("not bridged"); auction.depositFee(id2, 1 ether);
    }

    function test_reclaimBlockedAfterBridge() public {
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        router.bridge{value: 0.001 ether}(id);
        vm.warp(block.timestamp + 31 days);
        vm.expectRevert("nothing pending"); router.reclaim(id);
    }

    function test_reentrancyFromGateBlocked() public {
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        gate.setReenter(address(router), abi.encodeCall(WarpRouter.bridge, (id)));
        vm.expectRevert("reentrant"); router.bridge{value: 0.001 ether}(id);
    }

    function test_rejectsStrayEth() public {
        (bool ok,) = address(router).call{value: 1}("");
        assertFalse(ok);
    }

    function test_constructorValidation() public {
        vm.expectRevert("invalid config"); new WarpRouter(address(0), address(wrapper), address(gate), RECEIVER, multisig);
        vm.expectRevert("invalid config"); new WarpRouter(address(1), address(wrapper), address(gate), RECEIVER, address(0));
        vm.expectRevert("invalid receiver"); new WarpRouter(address(1), address(wrapper), address(gate), bytes32(0), multisig);
        bytes32 shared1 = router.SHARED_WALLET_1(); bytes32 shared2 = router.SHARED_WALLET_2();
        assertEq(shared1, 0x0034f8ee821a0386910574a3eb1c3b62ba1104436af6ab472749c72aa8b1cf51);
        assertEq(shared2, 0x8dd65b05855bc9d43f4d0d6dd8f29c106d09b306774737c85dca74d9220fc3a8);
        vm.expectRevert("shared wallet receiver"); new WarpRouter(address(1), address(wrapper), address(gate), shared1, multisig);
        vm.expectRevert("shared wallet receiver"); new WarpRouter(address(1), address(wrapper), address(gate), shared2, multisig);
        vm.expectRevert("not a contract"); new WarpRouter(address(1), alice, address(gate), RECEIVER, multisig);
        LiquidityMiningAuction.Terms memory t = LiquidityMiningAuction.Terms(alice, multisig, 1, keccak256("p"));
        vm.expectRevert("warp sink not a contract"); new LiquidityMiningAuction(address(pndc), address(fee), t, multisig);
        t.warpDeposit = address(router);
        vm.expectRevert("zero owner"); new LiquidityMiningAuction(address(pndc), address(fee), t, address(0));
    }

    event MockSent(bytes32 submissionId, address token, uint256 amount, uint256 chainIdTo, bytes receiver, bytes autoParams);
    event ReceiverProposed(bytes32 indexed proposed, uint256 activatesAt);
    event ReceiverRotated(bytes32 indexed previous, bytes32 indexed current);

    /* ------------------------------------------------ execution fee */

    /// Proposes a raise and waits out its 7-day timelock (rounds now follow ~69-minute spawn
    /// rounds, so a round no longer spans the timelock).
    function _enableFeeCap(uint256 bps) internal {
        vm.prank(multisig); router.setExecutionFeeCap(bps);
        vm.warp(block.timestamp + 7 days);
        assertEq(router.executionFeeCapBps(), bps);
    }

    function test_executionFeeDisabledByDefault() public {
        assertEq(router.executionFeeCapBps(), 0);
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        assertEq(router.maxExecutionFee(id), 0);
        vm.expectRevert("execution fee disabled"); router.bridgeWithExecutionFee{value: 0.001 ether}(id, 1);
        router.bridge{value: 0.001 ether}(id); // self-claim path still works
    }

    event ExecutionFeeCapProposed(uint256 bps, uint256 activatesAt);
    event ExecutionFeeCapSet(uint256 previousBps, uint256 newBps);

    function test_feeCapRaiseIsTimelockedLowerIsImmediate() public {
        vm.prank(alice); vm.expectRevert("not owner"); router.setExecutionFeeCap(10);
        vm.startPrank(multisig);
        vm.expectRevert("above hard ceiling"); router.setExecutionFeeCap(51);
        vm.expectEmit(false, false, false, true, address(router));
        emit ExecutionFeeCapProposed(50, block.timestamp + 7 days);
        router.setExecutionFeeCap(50);
        vm.stopPrank();
        vm.warp(block.timestamp + 7 days - 1);
        assertEq(router.executionFeeCapBps(), 0);
        vm.warp(block.timestamp + 1);
        assertEq(router.executionFeeCapBps(), 50);
        vm.startPrank(multisig);
        vm.expectEmit(false, false, false, true, address(router));
        emit ExecutionFeeCapSet(50, 20); // persisted raise then immediate cut
        router.setExecutionFeeCap(20);
        assertEq(router.executionFeeCapBps(), 20);
        router.setExecutionFeeCap(40); // raise again: pending, old cap stays
        assertEq(router.executionFeeCapBps(), 20);
        router.setExecutionFeeCap(0); // lowering also drops the pending raise
        assertEq(router.pendingExecutionFeeCapActivatesAt(), 0);
        vm.warp(block.timestamp + 30 days);
        assertEq(router.executionFeeCapBps(), 0);
        router.setExecutionFeeCap(30);
        router.cancelExecutionFeeCapProposal();
        vm.expectRevert("no proposal"); router.cancelExecutionFeeCapProposal();
        vm.stopPrank();
        vm.warp(block.timestamp + 30 days);
        assertEq(router.executionFeeCapBps(), 0);
    }

    function test_cannotCancelFeeCapAfterActivation() public {
        _enableFeeCap(10);
        vm.warp(block.timestamp + 7 days);
        vm.prank(multisig); vm.expectRevert("no proposal"); router.cancelExecutionFeeCapProposal();
        assertEq(router.executionFeeCapBps(), 10);
    }

    function test_executionFeeEncodesAutoParams() public {
        _enableFeeCap(50);
        uint256 id = _win(alice, 2 * ONE_T); auction.sendToWarp(id);
        uint256 lot = 2 * ONE_T / 1e15;
        uint256 maxFee = router.maxExecutionFee(id);
        assertEq(maxFee, lot * 50 / 10_000);
        bytes memory expected = abi.encode(WarpRouter.SubmissionAutoParamsTo(maxFee, 0, abi.encodePacked(RECEIVER), ""));
        assertEq(router.autoParamsFor(maxFee, RECEIVER), expected);
        vm.expectEmit(false, false, false, false, address(gate));
        emit MockSent(bytes32(0), address(wrapper), lot, 7565164, abi.encodePacked(RECEIVER), expected);
        vm.recordLogs();
        router.bridgeWithExecutionFee{value: 0.001 ether}(id, maxFee);
        assertEq(wrapper.balanceOf(address(gate)), lot);
    }

    function test_executionFeeCapAndZero() public {
        _enableFeeCap(50);
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        uint256 maxFee = router.maxExecutionFee(id);
        vm.expectRevert("execution fee too high"); router.bridgeWithExecutionFee{value: 0.001 ether}(id, maxFee + 1);
        vm.expectRevert("zero execution fee"); router.bridgeWithExecutionFee{value: 0.001 ether}(id, 0);
        assertEq(router.autoParamsFor(0, RECEIVER).length, 0);
        assertEq(router.maxExecutionFee(id + 1), 0);
    }

    function testFuzz_executionFeeWithinCap(uint256 fee_, uint256 capBps) public {
        capBps = bound(capBps, 1, 50);
        _enableFeeCap(capBps);
        uint256 id = _win(alice, 3 * ONE_T); auction.sendToWarp(id);
        uint256 maxFee = router.maxExecutionFee(id);
        assertEq(maxFee, (3 * ONE_T / 1e15) * capBps / 10_000);
        fee_ = bound(fee_, 1, maxFee);
        router.bridgeWithExecutionFee{value: 0.001 ether}(id, fee_);
        assertTrue(router.bridged(id) != bytes32(0));
    }

    /* ------------------------------------------------ receiver rotation */

    function test_rotationTimelockAndEvents() public {
        uint256 id = _win(alice, ONE_T); auction.sendToWarp(id);
        uint256 id2 = _live();
        pndc.mint(bob, ONE_T);
        vm.startPrank(bob); pndc.approve(address(auction), ONE_T); auction.deposit(id2, ONE_T, block.timestamp + 300); vm.stopPrank();
        vm.prank(alice); vm.expectRevert("not owner"); router.proposeReceiver(RECEIVER_2);
        bytes32 shared1 = router.SHARED_WALLET_1();
        vm.startPrank(multisig);
        vm.expectRevert("invalid receiver"); router.proposeReceiver(bytes32(0));
        vm.expectRevert("shared wallet receiver"); router.proposeReceiver(shared1);
        vm.expectRevert("same receiver"); router.proposeReceiver(RECEIVER);
        vm.expectEmit(true, false, false, true, address(router));
        emit ReceiverProposed(RECEIVER_2, block.timestamp + 7 days);
        router.proposeReceiver(RECEIVER_2);
        vm.stopPrank();
        assertEq(router.solanaReceiver(), RECEIVER);

        // a bridge before activation still pays the old receiver
        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert("not due"); router.activateReceiver();
        vm.expectEmit(true, false, true, true, address(router));
        emit Bridged(id, ONE_T, ONE_T / 1e15, bytes32(0), RECEIVER);
        router.bridge{value: 0.001 ether}(id);
        assertEq(router.solanaReceiver(), RECEIVER);

        vm.warp(router.pendingReceiverActivatesAt());
        assertEq(router.solanaReceiver(), RECEIVER_2);
        _settle(id2); auction.sendToWarp(id2);
        vm.expectEmit(true, true, false, false, address(router));
        emit ReceiverRotated(RECEIVER, RECEIVER_2);
        vm.expectEmit(true, false, true, true, address(router));
        emit Bridged(id2, ONE_T, ONE_T / 1e15, bytes32(0), RECEIVER_2);
        router.bridge{value: 0.001 ether}(id2);
        assertEq(router.pendingReceiver(), bytes32(0));
    }

    function test_rotationCancelAndReplace() public {
        vm.startPrank(multisig);
        router.proposeReceiver(RECEIVER_2);
        vm.warp(block.timestamp + 6 days);
        router.proposeReceiver(keccak256("third")); // replaces and restarts the timelock
        assertEq(router.pendingReceiverActivatesAt(), block.timestamp + 7 days);
        router.cancelReceiverProposal();
        vm.expectRevert("no proposal"); router.cancelReceiverProposal();
        vm.stopPrank();
        vm.warp(block.timestamp + 30 days);
        assertEq(router.solanaReceiver(), RECEIVER);
    }

    function test_cannotCancelAfterActivation() public {
        vm.prank(multisig); router.proposeReceiver(RECEIVER_2);
        vm.warp(block.timestamp + 7 days);
        router.activateReceiver();
        assertEq(router.solanaReceiver(), RECEIVER_2);
        vm.prank(multisig); vm.expectRevert("no proposal"); router.cancelReceiverProposal();
    }

    function testFuzz_bridgeConservesValue(uint256 billions, uint256 overpay) public {
        uint256 amt = ONE_T + bound(billions, 0, 1e6) * 1e27;
        overpay = bound(overpay, 0, 0.5 ether);
        uint256 id = _win(alice, amt); auction.sendToWarp(id);
        uint256 before = bob.balance;
        vm.prank(bob); router.bridge{value: 0.001 ether + overpay}(id);
        assertEq(bob.balance, before - 0.001 ether);
        assertEq(wrapper.balanceOf(address(gate)), amt / 1e15);
        assertEq(amt % 1e15, 0);
        assertEq(pndc.balanceOf(address(router)), 0);
        assertEq(router.totalPending(), 0);
    }
}
