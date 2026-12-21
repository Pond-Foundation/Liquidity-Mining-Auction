// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test} from "forge-std/Test.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {WarpRouter, IWarpRouter} from "../contracts/WarpRouter.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockPondWarp, MockDeBridgeGate} from "../contracts/mocks/MockBridge.sol";

contract WarpRouterTest is Test {
    uint256 internal constant ONE_T = 1_000_000_000_000 ether;
    bytes32 internal constant RECEIVER = 0x0034f8ee821a0386910574a3eb1c3b62ba1104436af6ab472749c72aa8b1cf51;
    MockERC20 internal pndc; MockERC20 internal fee;
    MockPondWarp internal wrapper; MockDeBridgeGate internal gate;
    WarpRouter internal router; LiquidityMiningAuction internal auction;
    address internal alice = makeAddr("alice"); address internal bob = makeAddr("bob");
    address internal multisig = makeAddr("multisig");

    event Bridged(uint256 indexed auctionId, uint256 pndcIn, uint256 wpondOut, bytes32 indexed submissionId, bytes32 solanaReceiver);

    function setUp() public {
        pndc = new MockERC20("Pond Coin", "PNDC"); fee = new MockERC20("Fee", "FEE");
        wrapper = new MockPondWarp(pndc); gate = new MockDeBridgeGate();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        router = new WarpRouter(predicted, address(wrapper), address(gate), RECEIVER);
        auction = new LiquidityMiningAuction(address(pndc), address(fee),
            LiquidityMiningAuction.Terms(address(router), multisig, 10000, keccak256("p")), multisig);
        assertEq(address(auction), predicted);
        wrapper.setSolver(address(router), true);
        vm.prank(multisig); auction.setPaused(false);
        vm.deal(alice, 1 ether); vm.deal(bob, 1 ether);
    }

    function _win(address who, uint256 amt) internal returns (uint256 id) {
        id = auction.currentAuctionId();
        pndc.mint(who, amt);
        vm.startPrank(who); pndc.approve(address(auction), amt); auction.deposit(id, amt, block.timestamp + 300); vm.stopPrank();
        vm.warp(auction.getAuction(id).expiresAt); auction.finalize(id);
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
        vm.expectRevert("invalid config"); new WarpRouter(address(0), address(wrapper), address(gate), RECEIVER);
        vm.expectRevert("invalid config"); new WarpRouter(address(1), address(wrapper), address(gate), bytes32(0));
        vm.expectRevert("not a contract"); new WarpRouter(address(1), alice, address(gate), RECEIVER);
        LiquidityMiningAuction.Terms memory t = LiquidityMiningAuction.Terms(alice, multisig, 1, keccak256("p"));
        vm.expectRevert("warp sink not a contract"); new LiquidityMiningAuction(address(pndc), address(fee), t, multisig);
        t.warpDeposit = address(router);
        vm.expectRevert("zero owner"); new LiquidityMiningAuction(address(pndc), address(fee), t, address(0));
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
