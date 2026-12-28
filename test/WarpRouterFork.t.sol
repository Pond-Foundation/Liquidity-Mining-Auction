// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test, Vm} from "forge-std/Test.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {WarpRouter, IWarpRouter} from "../contracts/WarpRouter.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";

interface IERC20View { function balanceOf(address) external view returns (uint256); }
interface IWrapperAdmin { function solver(address) external view returns (bool); }

/// Mainnet fork only: `forge test --match-contract WarpRouterForkTest --fork-url $ETH_RPC_URL`.
/// Reported as skipped when not forked from chain 1.
contract WarpRouterForkTest is Test {
    address internal constant KEEPER = address(0x4B33);
    address constant PNDC = 0x423f4e6138E475D85CF7Ea071AC92097Ed631eea;
    address constant WPOND = 0x4E810aD33733BEF360B12eB59C98c1D5D3A225F8;
    address constant WRAPPER_OWNER = 0xc687f96D50f70E20bd2C038901BF13a6c5E6d78E;
    address constant GATE = 0x43dE2d77BF8027e25dBD179B491e8d64f38398aA;
    /// Generated test pubkey; never a shared wallet.
    bytes32 constant RECEIVER = keccak256("lma-fork-test-dedicated-receiver");
    bytes32 constant SENT_TOPIC = keccak256("Sent(bytes32,bytes32,uint256,bytes,uint256,uint256,uint32,(uint256,uint256,uint256,bool,bool),bytes,address)");
    uint256 constant LOT = 1_000_000_000_000 ether; // one bounded 1T PNDC lot

    function test_fork_finalizeSendBridge() public { _run(false); }
    function test_fork_bridgeWithExecutionFee() public { _run(true); }

    function _run(bool withFee) internal {
        if (block.chainid != 1 || GATE.code.length == 0) { vm.skip(true); return; }
        address multisig = makeAddr("multisig");
        address bidder = makeAddr("bidder");
        MockERC20 feeToken = new MockERC20("Fee", "FEE");

        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        WarpRouter router = new WarpRouter(predicted, WPOND, GATE, RECEIVER, multisig);
        LiquidityMiningAuction auction = new LiquidityMiningAuction(PNDC, address(feeToken),
            LiquidityMiningAuction.Terms(address(router), multisig, 10000, keccak256("fork")), multisig);
        assertEq(address(auction), predicted);

        // Wrapper owner grants solver (selector 0x4c68aafd = setSolver(address,bool), owner-only).
        vm.prank(WRAPPER_OWNER);
        (bool ok,) = WPOND.call(abi.encodeWithSelector(bytes4(0x4c68aafd), address(router), true));
        assertTrue(ok);
        assertTrue(IWrapperAdmin(WPOND).solver(address(router)));

        if (withFee) {
            // Owner (multisig) raises the claimer-fee cap to the 50 bps ceiling; live after 7 days.
            vm.prank(multisig); router.setExecutionFeeCap(50);
            assertEq(router.executionFeeCapBps(), 0);
            vm.warp(block.timestamp + 7 days); // a ~69-minute round no longer spans the timelock
        }
        vm.prank(multisig); auction.setRoundKeeper(KEEPER);
        vm.prank(multisig); auction.setPaused(false);
        vm.prank(KEEPER); auction.openRound();
        deal(PNDC, bidder, LOT);
        vm.startPrank(bidder);
        (ok,) = PNDC.call(abi.encodeWithSignature("approve(address,uint256)", address(auction), LOT)); assertTrue(ok);
        auction.deposit(1, LOT, block.timestamp + 300);
        vm.stopPrank();
        vm.prank(KEEPER); auction.closeRound(1);
        vm.warp(auction.getAuction(1).expiresAt);
        auction.finalize(1);
        auction.sendToWarp(1);
        assertEq(router.pending(1), LOT);

        uint256 fee = router.quoteFee();
        assertGt(fee, 0);
        uint256 gateBefore = IERC20View(WPOND).balanceOf(GATE);
        address caller = makeAddr("keeper"); vm.deal(caller, 1 ether);
        vm.recordLogs();
        if (withFee) assertEq(router.executionFeeCapBps(), 50); // timelock passed before the round
        uint256 execFee = withFee ? router.maxExecutionFee(1) : 0;
        bytes memory expectedAuto = withFee
            ? abi.encode(WarpRouter.SubmissionAutoParamsTo(execFee, 0, abi.encodePacked(RECEIVER), ""))
            : bytes("");
        vm.prank(caller);
        bytes32 sid = withFee
            ? router.bridgeWithExecutionFee{value: fee + 0.01 ether}(1, execFee)
            : router.bridge{value: fee + 0.01 ether}(1);
        assertEq(caller.balance, 1 ether - fee, "excess refunded");

        uint256 wpondOut = LOT / 1e15;
        assertEq(IERC20View(WPOND).balanceOf(GATE), gateBefore + wpondOut, "wPOND locked in deBridgeGate");
        assertEq(IERC20View(WPOND).balanceOf(address(router)), 0);
        assertEq(IERC20View(PNDC).balanceOf(address(router)), 0);
        assertEq(router.bridged(1), sid);
        assertTrue(sid != bytes32(0));

        _checkLogs(vm.getRecordedLogs(), router, sid, wpondOut, expectedAuto);

        // fee funding opens only now that the live router reports the lot as bridged
        feeToken.mint(address(this), 1 ether); feeToken.approve(address(auction), 1 ether);
        auction.depositFee(1, 1 ether);
        auction.claimFor(1);
        assertEq(feeToken.balanceOf(bidder), 1 ether);
    }

    function _checkLogs(Vm.Log[] memory logs, WarpRouter router, bytes32 sid, uint256 wpondOut, bytes memory expectedAuto) internal {
        bool sawSent; bool sawBridged;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == GATE && logs[i].topics[0] == SENT_TOPIC) {
                _checkSent(logs[i], address(router), sid, wpondOut, expectedAuto);
                sawSent = true;
            }
            if (logs[i].emitter == address(router) && logs[i].topics[0] == IWarpRouter.Bridged.selector) {
                assertEq(logs[i].topics[2], sid);
                (uint256 pndcIn, uint256 out, bytes32 recv) = abi.decode(logs[i].data, (uint256, uint256, bytes32));
                assertEq(pndcIn, LOT); assertEq(out, wpondOut); assertEq(recv, RECEIVER);
                sawBridged = true;
            }
        }
        assertTrue(sawSent && sawBridged);
    }

    function _checkSent(Vm.Log memory l, address router, bytes32 sid, uint256 wpondOut, bytes memory expectedAuto) internal {
        (bytes32 submissionId, uint256 sentAmount, bytes memory receiver,,, FeeParams memory fp, bytes memory autoParams, address nativeSender) =
            abi.decode(l.data, (bytes32, uint256, bytes, uint256, uint32, FeeParams, bytes, address));
        assertEq(submissionId, sid);
        assertEq(uint256(l.topics[2]), 7565164);
        assertEq(keccak256(receiver), keccak256(abi.encodePacked(RECEIVER)));
        assertEq(keccak256(autoParams), keccak256(expectedAuto), "autoParams on Sent");
        assertEq(nativeSender, router);
        assertEq(fp.receivedAmount, wpondOut);
        assertEq(fp.transferFee, wpondOut * 10 / 10_000, "10 bps transfer fee");
        assertFalse(fp.useAssetFee);
        emit log_named_uint("Sent.amount", sentAmount);
        emit log_named_uint("Sent.fixFee", fp.fixFee);
        emit log_named_uint("Sent.transferFee", fp.transferFee);
    }

    struct FeeParams { uint256 receivedAmount; uint256 fixFee; uint256 transferFee; bool useAssetFee; bool isNativeToken; }
}
