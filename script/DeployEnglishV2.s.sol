// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Script, console} from "forge-std/Script.sol";
import {LiquidityMiningAuction} from "../contracts/LiquidityMiningAuction.sol";
import {WarpRouter} from "../contracts/WarpRouter.sol";

/// Deploys WarpRouter, then the auction with the router as its immutable warp sink, owned by a
/// multisig from construction. Deployment starts paused. The deployer key never owns anything.
/// Required env: AUCTION_OWNER_MULTISIG, AUCTION_FEE_TOKEN, AUCTION_WINNER_SHARE_BPS,
/// AUCTION_PROTOCOL_FEE_RECIPIENT, AUCTION_POLICY_HASH, WARP_SOLANA_RECEIVER (bytes32 of a
/// DEDICATED Solana wallet pubkey; zero and the shared bot wallets are rejected). The same
/// multisig owns the router, where it can only rotate the receiver (7-day timelock) and set the
/// claimer-fee cap (raises 7-day timelocked, lowering immediate, ceiling 50 bps; starts at 0).
/// Use a hardware wallet or Foundry keystore; this script never reads a raw private key.
contract DeployEnglishV2 is Script {
    address constant PNDC = 0x423f4e6138E475D85CF7Ea071AC92097Ed631eea;
    address constant WPOND_WRAPPER = 0x4E810aD33733BEF360B12eB59C98c1D5D3A225F8;
    address constant DEBRIDGE_GATE = 0x43dE2d77BF8027e25dBD179B491e8d64f38398aA;
    /// 1orFCnFfgwPzSgUaoK6Wr3MjgXZ7mtk8NGz9Hh4iWWL (Gigaswap / functionwallet, shared)
    bytes32 constant SHARED_FUNCTIONWALLET = 0x0034f8ee821a0386910574a3eb1c3b62ba1104436af6ab472749c72aa8b1cf51;
    /// AYg4dKoZJudVkD7Eu3ZaJjkzfoaATUqfiv8w8pS53opT (shared bot wallet)
    bytes32 constant SHARED_BOT_WALLET = 0x8dd65b05855bc9d43f4d0d6dd8f29c106d09b306774737c85dca74d9220fc3a8;

    function run() external returns (WarpRouter router, LiquidityMiningAuction deployed) {
        require(block.chainid == 1, "Ethereum mainnet (or mainnet fork) only");
        address multisig = vm.envAddress("AUCTION_OWNER_MULTISIG");
        require(multisig.code.length > 0, "owner must be a deployed multisig contract");
        address feeToken = vm.envAddress("AUCTION_FEE_TOKEN");
        uint256 share = vm.envUint("AUCTION_WINNER_SHARE_BPS");
        require(share <= 10000, "invalid share");
        bytes32 receiver = vm.envBytes32("WARP_SOLANA_RECEIVER");
        require(receiver != bytes32(0), "WARP_SOLANA_RECEIVER is zero");
        require(receiver != SHARED_FUNCTIONWALLET && receiver != SHARED_BOT_WALLET, "WARP_SOLANA_RECEIVER is a shared wallet");

        vm.startBroadcast();
        address deployer = msg.sender;
        // Router is created at nonce n, the auction at n + 1.
        address predictedAuction = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        router = new WarpRouter(predictedAuction, WPOND_WRAPPER, DEBRIDGE_GATE, receiver, multisig);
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
        require(router.solanaReceiver() == receiver && router.owner() == multisig, "router config mismatch");
        require(router.executionFeeCapBps() == 0 && router.pendingReceiver() == bytes32(0), "router must start with fee path off");
        require(address(router.gate()) == DEBRIDGE_GATE && address(router.wrapper()) == WPOND_WRAPPER && address(router.pndc()) == PNDC, "router immutables");
        console.log("WarpRouter", address(router));
        console.log("LiquidityMiningAuction", address(deployed));
        console.log("owner (multisig)", multisig);
    }
}
