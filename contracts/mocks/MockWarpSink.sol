// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// Records notifyWarp calls; stands in for WarpRouter in auction unit tests.
contract MockWarpSink {
    uint256 public calls;
    uint256 public lastAuctionId;
    uint256 public lastAmount;
    bool public shouldRevert;
    mapping(uint256 => bool) public reclaimed;
    mapping(uint256 => bytes32) public bridged;
    /// When true (default) a notified lot is treated as bridged at once.
    bool public autoBridge = true;
    function setRevert(bool v) external { shouldRevert = v; }
    function setAutoBridge(bool v) external { autoBridge = v; }
    /// Simulates router.reclaim: the lot was returned to the winner and never bridged.
    function simulateReclaim(uint256 id) external { reclaimed[id] = true; bridged[id] = bytes32(0); }
    function notifyWarp(uint256 auctionId, uint256 pndcAmount) external {
        require(!shouldRevert, "sink reverted");
        calls++; lastAuctionId = auctionId; lastAmount = pndcAmount;
        if (autoBridge) bridged[auctionId] = keccak256(abi.encode(auctionId, pndcAmount));
    }
}
