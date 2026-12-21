// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IWarpSink} from "./LiquidityMiningAuction.sol";

interface IWarpRouter is IWarpSink {
    event Bridged(uint256 indexed auctionId, uint256 pndcIn, uint256 wpondOut, bytes32 indexed submissionId, bytes32 solanaReceiver);
    function pending(uint256 auctionId) external view returns (uint256 pndcAmount);
    function bridged(uint256 auctionId) external view returns (bytes32 submissionId);
    function quoteFee() external view returns (uint256 nativeFee);
    function bridge(uint256 auctionId) external payable returns (bytes32 submissionId);
    function solanaReceiver() external view returns (bytes32);
}

/// @notice Extensions used by the auction and the hub.
interface IWarpRouterV2 is IWarpRouter {
    event ReceiverProposed(bytes32 indexed proposed, uint256 activatesAt);
    event ReceiverProposalCancelled(bytes32 indexed proposed);
    event ReceiverRotated(bytes32 indexed previous, bytes32 indexed current);
    function bridgeWithExecutionFee(uint256 auctionId, uint256 executionFeeWpond) external payable returns (bytes32 submissionId);
    function maxExecutionFee(uint256 auctionId) external view returns (uint256 wpondAmount);
    event ExecutionFeeCapProposed(uint256 bps, uint256 activatesAt);
    event ExecutionFeeCapProposalCancelled(uint256 bps);
    event ExecutionFeeCapSet(uint256 previousBps, uint256 newBps);
    function executionFeeCapBps() external view returns (uint256);
    function setExecutionFeeCap(uint256 bps) external;
    function cancelExecutionFeeCapProposal() external;
    function reclaimed(uint256 auctionId) external view returns (bool);
    function proposeReceiver(bytes32 newReceiver) external;
    function cancelReceiverProposal() external;
    function activateReceiver() external;
}

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

/// @notice "POND COIN - WARPED" (0x4E81...25F8). `warp` is solver-only, pulls PNDC with
/// transferFrom and mints floor(pndc / 1e15) wPOND (3 decimals); remainder dust is kept by it.
interface IPondWarp {
    function underlyingToken() external view returns (address);
    function decimals() external view returns (uint8);
    function warp(uint256 pndcAmount) external;
}

/// @notice deBridgeGate (asset transfers, not DLN). Source v4.2.1.
interface IDeBridgeGate {
    function send(
        address tokenAddress,
        uint256 amount,
        uint256 chainIdTo,
        bytes memory receiver,
        bytes memory permitEnvelope,
        bool useAssetFee,
        uint32 referralCode,
        bytes calldata autoParams
    ) external payable returns (bytes32 submissionId);
    function globalFixedNativeFee() external view returns (uint256);
    function getChainToConfig(uint256 chainId) external view returns (uint256 fixedNativeFee, bool isSupported, uint16 transferFeeBps);
    function feeDiscount(address who) external view returns (uint16 discountFixBps, uint16 discountTransferBps);
}

interface IAuctionWinner {
    struct Auction { uint256 startAt; uint256 expiresAt; bool finalized; address winner; uint256 winningBid; bool sentToWarp; }
    function getAuction(uint256 id) external view returns (Auction memory);
}

/// @title WarpRouter
/// @notice Custody between the auction and deBridge. Receives exactly the winning PNDC of a
/// round from the auction, then anyone can bridge it: PNDC -> wPOND (wrapper) ->
/// deBridgeGate.send to the Solana receiver. Bridging and reclaiming are permissionless. The owner
/// multisig can only rotate the receiver and raise the claimer-fee cap (both behind a 7-day
/// public timelock), or lower that cap immediately.
contract WarpRouter is IWarpRouterV2 {
    uint256 public constant SOLANA_CHAIN_ID = 7565164;
    /// @notice PNDC (18 dec) per smallest wPOND unit (3 dec).
    uint256 public constant SCALE = 1e15;
    /// @notice If a notified lot cannot be bridged (e.g. the wrapper owner revokes solver),
    /// anyone can return it to the round's recorded winner after this delay.
    uint256 public constant RECLAIM_DELAY = 30 days;
    /// @notice A receiver rotation can only take effect this long after it is proposed.
    uint256 public constant RECEIVER_TIMELOCK = 7 days;
    /// @notice Hard ceiling for the owner-set claimer reward cap, in bps of the wPOND lot (0.5 %).
    uint256 public constant MAX_EXECUTION_FEE_BPS = 50;
    /// @notice Shared bot wallets that must never receive auction liquidity.
    bytes32 public constant SHARED_WALLET_1 = 0x0034f8ee821a0386910574a3eb1c3b62ba1104436af6ab472749c72aa8b1cf51; // 1orFCnFf...WWL
    bytes32 public constant SHARED_WALLET_2 = 0x8dd65b05855bc9d43f4d0d6dd8f29c106d09b306774737c85dca74d9220fc3a8; // AYg4dKoZ...opT

    address public immutable auction;
    IERC20Min public immutable pndc;
    IPondWarp public immutable wrapper;
    IDeBridgeGate public immutable gate;
    /// @notice Multisig allowed to propose / cancel receiver rotations. Nothing else.
    address public immutable owner;

    bytes32 private receiver;
    bytes32 public pendingReceiver;
    uint256 public pendingReceiverActivatesAt;
    /// @dev Active claimer-reward cap. Starts at 0: bridgeWithExecutionFee is disabled until the
    /// owner raises it (7-day timelock). Lowering is immediate.
    uint256 private feeCapBps;
    uint256 public pendingExecutionFeeCapBps;
    uint256 public pendingExecutionFeeCapActivatesAt;

    mapping(uint256 => uint256) public pending;
    mapping(uint256 => bytes32) public bridged;
    mapping(uint256 => uint256) public notifiedAt;
    mapping(uint256 => bool) public reclaimed;
    /// @notice Sum of all `pending` lots; the PNDC balance always covers it.
    uint256 public totalPending;
    uint256 private entered;

    event WarpNotified(uint256 indexed auctionId, uint256 pndcAmount);
    event Reclaimed(uint256 indexed auctionId, address indexed winner, uint256 pndcAmount);

    modifier nonReentrant() { require(entered == 0, "reentrant"); entered = 1; _; entered = 0; }
    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }

    /// @param auction_ May be a precomputed CREATE address (the auction is deployed right after).
    /// @param owner_ Multisig that may rotate the receiver (timelocked).
    constructor(address auction_, address wrapper_, address gate_, bytes32 solanaReceiver_, address owner_) {
        require(auction_ != address(0) && owner_ != address(0), "invalid config");
        _checkReceiver(solanaReceiver_);
        require(wrapper_.code.length > 0 && gate_.code.length > 0, "not a contract");
        require(IPondWarp(wrapper_).decimals() == 3, "unexpected wPOND decimals");
        auction = auction_;
        wrapper = IPondWarp(wrapper_);
        pndc = IERC20Min(IPondWarp(wrapper_).underlyingToken());
        gate = IDeBridgeGate(gate_);
        owner = owner_;
        receiver = solanaReceiver_;
    }

    function _checkReceiver(bytes32 r) internal pure {
        require(r != bytes32(0), "invalid receiver");
        require(r != SHARED_WALLET_1 && r != SHARED_WALLET_2, "shared wallet receiver");
    }

    /// @notice Receiver used by the next bridge: the pending one once its timelock has passed.
    function solanaReceiver() public view returns (bytes32) {
        if (pendingReceiver != bytes32(0) && block.timestamp >= pendingReceiverActivatesAt) return pendingReceiver;
        return receiver;
    }

    /// @notice Owner proposes a new receiver; replaces any earlier proposal and restarts the timelock.
    function proposeReceiver(bytes32 newReceiver) external onlyOwner {
        _activateIfDue();
        _checkReceiver(newReceiver);
        require(newReceiver != receiver, "same receiver");
        pendingReceiver = newReceiver;
        pendingReceiverActivatesAt = block.timestamp + RECEIVER_TIMELOCK;
        emit ReceiverProposed(newReceiver, pendingReceiverActivatesAt);
    }

    function cancelReceiverProposal() external onlyOwner {
        _activateIfDue(); // a proposal past its timelock is already live and cannot be cancelled
        bytes32 proposed = pendingReceiver;
        require(proposed != bytes32(0), "no proposal");
        pendingReceiver = bytes32(0);
        pendingReceiverActivatesAt = 0;
        emit ReceiverProposalCancelled(proposed);
    }

    /// @notice Permissionless: persist a due rotation (bridge does this automatically).
    function activateReceiver() external {
        require(pendingReceiver != bytes32(0) && block.timestamp >= pendingReceiverActivatesAt, "not due");
        _activateIfDue();
    }

    function _activateIfDue() internal {
        bytes32 next = pendingReceiver;
        if (next == bytes32(0) || block.timestamp < pendingReceiverActivatesAt) return;
        emit ReceiverRotated(receiver, next);
        receiver = next;
        pendingReceiver = bytes32(0);
        pendingReceiverActivatesAt = 0;
    }

    /// @notice Called by the auction right after it transferred `pndcAmount` PNDC here.
    /// Rejects amounts that would leave wrapper dust (auction bids are whole billions, so a
    /// real lot is always a multiple of 1e15).
    function notifyWarp(uint256 auctionId, uint256 pndcAmount) external nonReentrant {
        require(msg.sender == auction, "only auction");
        require(pndcAmount >= SCALE && pndcAmount % SCALE == 0, "dust amount");
        require(notifiedAt[auctionId] == 0, "already notified");
        require(pndc.balanceOf(address(this)) >= totalPending + pndcAmount, "amount not received");
        pending[auctionId] = pndcAmount;
        notifiedAt[auctionId] = block.timestamp;
        totalPending += pndcAmount;
        emit WarpNotified(auctionId, pndcAmount);
    }

    /// @notice deBridge fixed native fee for a Solana transfer from this contract.
    function quoteFee() public view returns (uint256 nativeFee) {
        (uint256 fixedFee, bool supported,) = gate.getChainToConfig(SOLANA_CHAIN_ID);
        require(supported, "solana not supported");
        if (fixedFee == 0) fixedFee = gate.globalFixedNativeFee();
        (uint16 discountFixBps,) = gate.feeDiscount(address(this));
        nativeFee = fixedFee - (fixedFee * discountFixBps) / 10_000;
    }

    /// @notice Active cap in bps (a raise counts once its timelock has passed).
    function executionFeeCapBps() public view returns (uint256) {
        if (pendingExecutionFeeCapActivatesAt != 0 && block.timestamp >= pendingExecutionFeeCapActivatesAt) {
            return pendingExecutionFeeCapBps;
        }
        return feeCapBps;
    }

    /// @notice Owner sets the claimer-reward cap. Lowering (or equal) applies now and drops any
    /// pending raise; raising applies after RECEIVER_TIMELOCK (7 days). Never above 50 bps.
    function setExecutionFeeCap(uint256 bps) external onlyOwner {
        require(bps <= MAX_EXECUTION_FEE_BPS, "above hard ceiling");
        _activateFeeCapIfDue();
        uint256 current = feeCapBps;
        if (bps <= current) {
            if (pendingExecutionFeeCapActivatesAt != 0) emit ExecutionFeeCapProposalCancelled(pendingExecutionFeeCapBps);
            pendingExecutionFeeCapBps = 0;
            pendingExecutionFeeCapActivatesAt = 0;
            feeCapBps = bps;
            emit ExecutionFeeCapSet(current, bps);
        } else {
            pendingExecutionFeeCapBps = bps;
            pendingExecutionFeeCapActivatesAt = block.timestamp + RECEIVER_TIMELOCK;
            emit ExecutionFeeCapProposed(bps, pendingExecutionFeeCapActivatesAt);
        }
    }

    function cancelExecutionFeeCapProposal() external onlyOwner {
        _activateFeeCapIfDue(); // a raise past its timelock is already live
        require(pendingExecutionFeeCapActivatesAt != 0, "no proposal");
        emit ExecutionFeeCapProposalCancelled(pendingExecutionFeeCapBps);
        pendingExecutionFeeCapBps = 0;
        pendingExecutionFeeCapActivatesAt = 0;
    }

    function _activateFeeCapIfDue() internal {
        if (pendingExecutionFeeCapActivatesAt == 0 || block.timestamp < pendingExecutionFeeCapActivatesAt) return;
        emit ExecutionFeeCapSet(feeCapBps, pendingExecutionFeeCapBps);
        feeCapBps = pendingExecutionFeeCapBps;
        pendingExecutionFeeCapBps = 0;
        pendingExecutionFeeCapActivatesAt = 0;
    }

    /// @notice Largest claimer reward (wPOND raw units) accepted for a pending lot right now.
    function maxExecutionFee(uint256 auctionId) public view returns (uint256) {
        return (pending[auctionId] / SCALE) * executionFeeCapBps() / 10_000;
    }

    /// @notice Permissionless. Pay at least quoteFee(); the excess is refunded to the caller.
    /// No autoParams: the Solana receiver (or anyone) must submit the claim on Solana.
    function bridge(uint256 auctionId) external payable nonReentrant returns (bytes32 submissionId) {
        return _bridge(auctionId, 0);
    }

    /// @notice Like bridge, but pays deBridge claimers `executionFeeWpond` (wPOND raw units, out
    /// of the lot, at most maxExecutionFee) to claim on Solana automatically.
    function bridgeWithExecutionFee(uint256 auctionId, uint256 executionFeeWpond)
        external payable nonReentrant returns (bytes32 submissionId)
    {
        require(executionFeeWpond > 0, "zero execution fee");
        _activateFeeCapIfDue();
        require(feeCapBps > 0, "execution fee disabled");
        require(executionFeeWpond <= maxExecutionFee(auctionId), "execution fee too high");
        return _bridge(auctionId, executionFeeWpond);
    }

    /// @notice deBridge SubmissionAutoParamsTo for a Solana claim: no flags, the receiver as
    /// 32-byte fallback, empty data (no external call).
    function autoParamsFor(uint256 executionFeeWpond, bytes32 solanaReceiver_) public pure returns (bytes memory) {
        if (executionFeeWpond == 0) return "";
        return abi.encode(SubmissionAutoParamsTo(executionFeeWpond, 0, abi.encodePacked(solanaReceiver_), ""));
    }

    struct SubmissionAutoParamsTo { uint256 executionFee; uint256 flags; bytes fallbackAddress; bytes data; }

    function _bridge(uint256 auctionId, uint256 executionFeeWpond) internal returns (bytes32 submissionId) {
        _activateIfDue();
        bytes32 to = receiver;
        uint256 pndcIn = pending[auctionId];
        require(pndcIn > 0, "nothing pending");
        uint256 fee = quoteFee();
        require(msg.value >= fee, "fee too low");
        pending[auctionId] = 0;
        totalPending -= pndcIn;
        uint256 ethBefore = address(this).balance - msg.value;

        uint256 wpondOut = _warp(pndcIn);
        submissionId = _send(wpondOut, fee, to, executionFeeWpond);
        bridged[auctionId] = submissionId;
        emit Bridged(auctionId, pndcIn, wpondOut, submissionId, to);

        uint256 refund = address(this).balance - ethBefore;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "refund failed");
        }
    }

    /// @dev Wraps exactly pndcIn (a multiple of SCALE) and checks the minted amount.
    function _warp(uint256 pndcIn) internal returns (uint256 wpondOut) {
        IERC20Min wpond = IERC20Min(address(wrapper));
        uint256 wBefore = wpond.balanceOf(address(this));
        require(pndc.approve(address(wrapper), pndcIn), "approve failed");
        wrapper.warp(pndcIn);
        wpondOut = wpond.balanceOf(address(this)) - wBefore;
        require(wpondOut == pndcIn / SCALE, "inexact warp");
    }

    /// @dev Sends all wpondOut through deBridgeGate and checks nothing is left behind.
    function _send(uint256 wpondOut, uint256 fee, bytes32 to, uint256 executionFeeWpond) internal returns (bytes32 submissionId) {
        IERC20Min wpond = IERC20Min(address(wrapper));
        uint256 wAfterSend = wpond.balanceOf(address(this)) - wpondOut;
        require(wpond.approve(address(gate), wpondOut), "approve failed");
        submissionId = gate.send{value: fee}(
            address(wrapper), wpondOut, SOLANA_CHAIN_ID, abi.encodePacked(to), "", false, 0,
            autoParamsFor(executionFeeWpond, to)
        );
        require(submissionId != bytes32(0), "no submission");
        require(wpond.balanceOf(address(this)) == wAfterSend, "wpond left behind");
    }

    /// @notice Last-resort exit if a lot stays unbridged for RECLAIM_DELAY: anyone can return the
    /// PNDC to the round's recorded winner (never to the caller or an admin).
    function reclaim(uint256 auctionId) external nonReentrant {
        uint256 amount = pending[auctionId];
        require(amount > 0, "nothing pending");
        require(block.timestamp >= notifiedAt[auctionId] + RECLAIM_DELAY, "too early");
        address winner = IAuctionWinner(auction).getAuction(auctionId).winner;
        require(winner != address(0), "no winner");
        pending[auctionId] = 0;
        totalPending -= amount;
        reclaimed[auctionId] = true;
        require(pndc.transfer(winner, amount), "transfer failed");
        emit Reclaimed(auctionId, winner, amount);
    }

    /// @dev deBridgeGate refunds fee overpayment to its caller; nothing else may send ETH.
    receive() external payable { require(msg.sender == address(gate), "only gate"); }
}
