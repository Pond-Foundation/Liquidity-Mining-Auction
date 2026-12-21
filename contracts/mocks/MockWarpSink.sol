// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// Records notifyWarp calls; stands in for WarpRouter in auction unit tests.
contract MockWarpSink {
    uint256 public calls;
    uint256 public lastAuctionId;
    uint256 public lastAmount;
    bool public shouldRevert;
    mapping(uint256 => bool) public reclaimed;
    function setRevert(bool v) external { shouldRevert = v; }
    function setReclaimed(uint256 id, bool v) external { reclaimed[id] = v; }
    function notifyWarp(uint256 auctionId, uint256 pndcAmount) external {
        require(!shouldRevert, "sink reverted");
        calls++; lastAuctionId = auctionId; lastAmount = pndcAmount;
    }
}
