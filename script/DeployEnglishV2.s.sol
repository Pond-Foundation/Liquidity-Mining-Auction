// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Script, console} from "forge-std/Script.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {WarpRouter} from "../contracts/WarpRouter.sol";

/// Deploys WarpRouter, then the auction with the router as its immutable warp sink, owned by a
/// multisig from construction. Deployment starts paused. The deployer key never owns anything.
/// Required env: AUCTION_OWNER_MULTISIG, AUCTION_FEE_TOKEN, AUCTION_WINNER_SHARE_BPS,
/// AUCTION_PROTOCOL_FEE_RECIPIENT, AUCTION_POLICY_HASH, WARP_SOLANA_RECEIVER (bytes32 pubkey).
/// Use a hardware wallet or Foundry keystore; this script never reads a raw private key.
contract DeployEnglishV2 is Script {
    address constant PNDC = 0x423f4e6138E475D85CF7Ea071AC92097Ed631eea;
    address constant WPOND_WRAPPER = 0x4E810aD33733BEF360B12eB59C98c1D5D3A225F8;
    address constant DEBRIDGE_GATE = 0x43dE2d77BF8027e25dBD179B491e8d64f38398aA;

    function run() external returns (WarpRouter router, LiquidityMiningAuction deployed) {
        require(block.chainid == 1, "Ethereum mainnet (or mainnet fork) only");
        address multisig = vm.envAddress("AUCTION_OWNER_MULTISIG");
        require(multisig.code.length > 0, "owner must be a deployed multisig contract");
        address feeToken = vm.envAddress("AUCTION_FEE_TOKEN");
        uint256 share = vm.envUint("AUCTION_WINNER_SHARE_BPS");
        require(share <= 10000, "invalid share");
        bytes32 receiver = vm.envBytes32("WARP_SOLANA_RECEIVER");

        vm.startBroadcast();
        address deployer = msg.sender;
        // Router is created at nonce n, the auction at n + 1.
        address predictedAuction = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        router = new WarpRouter(predictedAuction, WPOND_WRAPPER, DEBRIDGE_GATE, receiver);
        LiquidityMiningAuction.Terms memory terms = LiquidityMiningAuction.Terms(
            address(router), vm.envAddress("AUCTION_PROTOCOL_FEE_RECIPIENT"),
            uint16(share), vm.envBytes32("AUCTION_POLICY_HASH")
        );
        deployed = new LiquidityMiningAuction(PNDC, feeToken, terms, multisig);
        vm.stopBroadcast();

        require(address(deployed) == predictedAuction && router.auction() == address(deployed), "router/auction mismatch");
        require(deployed.warpSink() == address(router), "sink not pinned");
        require(deployed.owner() == multisig && deployed.owner() != deployer, "owner not multisig");
        require(deployed.isPaused() && !deployed.hasLaunched(), "unsafe deployment");
        require(router.solanaReceiver() == receiver, "receiver mismatch");
        console.log("WarpRouter", address(router));
        console.log("LiquidityMiningAuction", address(deployed));
        console.log("owner (multisig)", multisig);
    }
}
