// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "./MockERC20.sol";

/// 3-decimal wrapper mirroring the live "POND COIN - WARPED" semantics: solver-only warp,
/// pulls the full PNDC amount, mints floor(amount / 1e15).
contract MockPondWarp {
    string public constant name = "POND COIN - WARPED";
    uint8 public constant decimals = 3;
    MockERC20 public immutable underlying;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public solver;
    constructor(MockERC20 u) { underlying = u; }
    function underlyingToken() external view returns (address) { return address(underlying); }
    function setSolver(address s, bool v) external { solver[s] = v; }
    function warp(uint256 amount) external {
        require(solver[msg.sender], "not solver");
        require(underlying.transferFrom(msg.sender, address(this), amount), "pull");
        balanceOf[msg.sender] += amount / 1e15;
    }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) { balanceOf[msg.sender] -= a; balanceOf[to] += a; return true; }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[to] += a; return true;
    }
}

interface ITokenLike { function transferFrom(address, address, uint256) external returns (bool); }

/// Minimal deBridgeGate: fixed native fee, refunds overpayment, locks the token.
contract MockDeBridgeGate {
    struct AutoParams { uint256 executionFee; uint256 flags; bytes fallbackAddress; bytes data; }
    uint256 public globalFixedNativeFee = 0.001 ether;
    uint256 public chainFixedFee;
    bool public supported = true;
    uint16 public discountFix;
    uint256 public nonce;
    bool public reenter;
    address public reenterTarget;
    bytes public reenterData;
    event MockSent(bytes32 submissionId, address token, uint256 amount, uint256 chainIdTo, bytes receiver, bytes autoParams);
    function setFees(uint256 global, uint256 chain, bool isSupported, uint16 disc) external {
        globalFixedNativeFee = global; chainFixedFee = chain; supported = isSupported; discountFix = disc;
    }
    function setReenter(address target, bytes calldata data) external { reenter = true; reenterTarget = target; reenterData = data; }
    function getChainToConfig(uint256) external view returns (uint256, bool, uint16) { return (chainFixedFee, supported, 10); }
    function feeDiscount(address) external view returns (uint16, uint16) { return (discountFix, 0); }
    function send(address token, uint256 amount, uint256 chainIdTo, bytes memory receiver, bytes memory, bool, uint32, bytes calldata autoParams)
        external payable returns (bytes32 submissionId)
    {
        uint256 fee = chainFixedFee == 0 ? globalFixedNativeFee : chainFixedFee;
        fee -= fee * discountFix / 10_000;
        require(msg.value >= fee, "fee");
        require(ITokenLike(token).transferFrom(msg.sender, address(this), amount), "pull");
        if (reenter) { reenter = false; (bool ok, bytes memory ret) = reenterTarget.call(reenterData); if (!ok) assembly { revert(add(ret, 32), mload(ret)) } }
        submissionId = keccak256(abi.encodePacked(token, amount, chainIdTo, receiver, ++nonce));
        if (autoParams.length > 0) {
            AutoParams memory ap = abi.decode(autoParams, (AutoParams));
            require(ap.executionFee <= amount, "ProposedFeeTooHigh");
        }
        if (msg.value > fee) payable(msg.sender).transfer(msg.value - fee);
        emit MockSent(submissionId, token, amount, chainIdTo, receiver, autoParams);
    }
}
