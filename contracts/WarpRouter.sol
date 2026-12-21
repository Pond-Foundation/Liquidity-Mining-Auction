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
/// @notice Ownerless custody between the auction and deBridge. Receives exactly the winning
/// PNDC of a round from the auction, then anyone can `bridge` it: PNDC -> wPOND (wrapper) ->
/// deBridgeGate.send to a Solana receiver fixed at deployment. Nothing here can redirect funds.
contract WarpRouter is IWarpRouter {
    uint256 public constant SOLANA_CHAIN_ID = 7565164;
    /// @notice PNDC (18 dec) per smallest wPOND unit (3 dec).
    uint256 public constant SCALE = 1e15;
    /// @notice If a notified lot cannot be bridged (e.g. the wrapper owner revokes solver),
    /// anyone can return it to the round's recorded winner after this delay.
    uint256 public constant RECLAIM_DELAY = 30 days;

    address public immutable auction;
    IERC20Min public immutable pndc;
    IPondWarp public immutable wrapper;
    IDeBridgeGate public immutable gate;
    bytes32 public immutable solanaReceiver;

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

    /// @param auction_ May be a precomputed CREATE address (the auction is deployed right after).
    constructor(address auction_, address wrapper_, address gate_, bytes32 solanaReceiver_) {
        require(auction_ != address(0) && solanaReceiver_ != bytes32(0), "invalid config");
        require(wrapper_.code.length > 0 && gate_.code.length > 0, "not a contract");
        require(IPondWarp(wrapper_).decimals() == 3, "unexpected wPOND decimals");
        auction = auction_;
        wrapper = IPondWarp(wrapper_);
        pndc = IERC20Min(IPondWarp(wrapper_).underlyingToken());
        gate = IDeBridgeGate(gate_);
        solanaReceiver = solanaReceiver_;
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

    /// @notice Permissionless. Pay at least quoteFee(); the excess is refunded to the caller.
    function bridge(uint256 auctionId) external payable nonReentrant returns (bytes32 submissionId) {
        uint256 pndcIn = pending[auctionId];
        require(pndcIn > 0, "nothing pending");
        uint256 fee = quoteFee();
        require(msg.value >= fee, "fee too low");
        pending[auctionId] = 0;
        totalPending -= pndcIn;

        uint256 ethBefore = address(this).balance - msg.value;
        IERC20Min wpond = IERC20Min(address(wrapper));
        uint256 wBefore = wpond.balanceOf(address(this));
        require(pndc.approve(address(wrapper), pndcIn), "approve failed");
        wrapper.warp(pndcIn);
        uint256 wpondOut = wpond.balanceOf(address(this)) - wBefore;
        require(wpondOut == pndcIn / SCALE, "inexact warp");

        require(wpond.approve(address(gate), wpondOut), "approve failed");
        submissionId = gate.send{value: fee}(
            address(wrapper), wpondOut, SOLANA_CHAIN_ID, abi.encodePacked(solanaReceiver), "", false, 0, ""
        );
        require(submissionId != bytes32(0), "no submission");
        require(wpond.balanceOf(address(this)) == wBefore, "wpond left behind");
        bridged[auctionId] = submissionId;
        emit Bridged(auctionId, pndcIn, wpondOut, submissionId, solanaReceiver);

        uint256 refund = address(this).balance - ethBefore;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "refund failed");
        }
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
