// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Contract that receives the winning PNDC of a round. Called right after the transfer.
interface IWarpSink { function notifyWarp(uint256 auctionId, uint256 pndcAmount) external; }
/// @notice The router reports the deBridge submission of a bridged lot (zero until bridged).
interface IWarpBridgeStatus { function bridged(uint256 auctionId) external view returns (bytes32); }

/// @notice Round-bound English auction. Winning PNDC goes to an immutable warp sink contract
/// (WarpRouter); that transfer is not evidence of wrapper minting or cross-chain delivery.
/// @dev Rounds follow Pond spawn rounds (owner ruling 2026-12-27): the round keeper opens a round
/// when a spawn round opens and closes it when the spawn round ends. There is no maximum round
/// length. While a round is open its end is unset (OPEN_ENDED) and every bidder can exit at any
/// time, so a keeper that stops calling can never trap a bid. closeRound starts a short closing
/// window: no exits, and a late bid extends the end (capped).
contract LiquidityMiningAuction {
    uint256 public constant VERSION = 4;
    /// @notice expiresAt of an open round the keeper has not closed yet.
    uint256 public constant OPEN_ENDED = type(uint256).max;
    /// @notice closeRound sets the end this far ahead: the closing window. Equals EXIT_LOCK_WINDOW,
    /// so exits lock the moment a round starts closing.
    uint256 public constant CLOSING_WINDOW = 5 minutes;
    uint256 public constant MIN_BID = 1_000_000_000_000 ether;
    uint256 public constant ONE_BILLION = 1_000_000_000 ether;
    /// @notice Active bidders per round. When full, a new bidder must outbid the smallest active
    /// bid, which is evicted to a pull refund (so slots cannot be squatted with minimum bids).
    uint256 public constant MAX_PARTICIPANTS = 256;
    uint256 public constant OWNERSHIP_DELAY = 2 days;
    /// @notice A bid placed this close to the end pushes the end to `now + SOFT_CLOSE_WINDOW`.
    /// Sized for a ~69-minute spawn round (was 15 minutes for 7-day rounds).
    uint256 public constant SOFT_CLOSE_WINDOW = 2 minutes;
    /// @notice Total soft-close extension can never exceed this past the closing end.
    uint256 public constant MAX_EXTENSION = 10 minutes;
    /// @notice Exits are blocked once the round is this close to its (current) end. Must exceed
    /// SOFT_CLOSE_WINDOW so an extension can never reopen the exit door. Was 1 hour.
    uint256 public constant EXIT_LOCK_WINDOW = 5 minutes;
    /// @notice After finalize, the winning PNDC must reach the warp sink within this period;
    /// afterwards only the winner can reclaim it.
    uint256 public constant WARP_GRACE_PERIOD = 14 days;
    /// @notice finalize is blocked while paused (so the unpause clock credit always applies),
    /// unless the pause has lasted this long: then settlement reopens so escrow is never frozen.
    uint256 public constant PAUSE_SETTLEMENT_DELAY = 30 days;
    /// @notice Paused time after finalize is added to a round's warp deadline (sendToWarp is
    /// blocked while paused), but never more than this in total, so the winner's escape is
    /// always open by finalizedAt + WARP_GRACE_PERIOD + MAX_WARP_PAUSE_CREDIT (44 days).
    uint256 public constant MAX_WARP_PAUSE_CREDIT = 30 days;
    struct Terms {
        address warpDeposit;
        address protocolFeeRecipient;
        uint16 winnerShareBps;
        bytes32 policyHash;
    }
    struct Auction {
        uint256 startAt;
        uint256 expiresAt;
        bool finalized;
        address winner;
        uint256 winningBid;
        bool sentToWarp;
    }
    struct Position { uint256 amount; uint256 index; bool active; uint256 sequence; }
    struct FeeVault { uint256 funded; uint256 claimed; }
    IERC20 public immutable auctionToken;
    IERC20 public immutable feeToken;
    /// @notice Every round's `warpDeposit` must equal this contract (the WarpRouter).
    address public immutable warpSink;
    address public owner;
    /// @notice Opens and closes rounds (the hub's Ethereum key). Set by the owner; can do nothing else.
    address public roundKeeper;
    address public pendingOwner;
    uint256 public ownershipReadyAt;
    Terms public nextTerms;
    mapping(uint256 => Terms) public auctionTerms;
    uint256 public currentAuctionId;
    mapping(uint256 => Auction) public auctions;
    mapping(uint256 => mapping(address => Position)) public positions;
    mapping(uint256 => address[]) private participants;
    mapping(uint256 => FeeVault) public feeVaults;
    mapping(address => uint256) public protocolFees;
    uint256 public totalEscrowed;
    uint256 public totalFeeLiability;
    uint256 private sequence;
    uint256 private entered;
    bool public isPaused;
    bool public hasLaunched;
    /// @notice Latest possible end of a round: its scheduled end plus MAX_EXTENSION.
    mapping(uint256 => uint256) public hardCloseAt;
    mapping(uint256 => uint256) public finalizedAt;
    mapping(uint256 => bool) public winnerReclaimed;
    /// @notice When the current pause began (0 while running). Unpausing adds the paused time
    /// to the live round so bidders never lose time to a pause.
    uint256 public pausedAt;
    /// @notice Seconds spent paused in completed pauses since launch.
    uint256 public totalPausedTime;
    /// @dev pausedClock() when each round was finalized.
    mapping(uint256 => uint256) private pausedClockAtFinalize;
    /// @dev Every pause's start time and totalPausedTime at that start (append-only).
    struct PauseStart { uint64 at; uint192 clock; }
    PauseStart[] private pauseLog;
    /// @dev pauseLog.length when each round was finalized (its later pauses start there).
    mapping(uint256 => uint256) private pauseLogAtFinalize;
    /// @dev At most this many pauses after finalize are credited to a round's warp deadline
    /// (bounds warpDeadline's gas; later pauses never extend it, which only favors the winner).
    uint256 internal constant MAX_WARP_PAUSES = 32;
    /// @notice PNDC owed to bidders evicted from a full round (pull-style; see withdrawRefund).
    /// Counted in totalEscrowed until withdrawn.
    mapping(address => uint256) public refunds;

    event AuctionStarted(uint256 indexed auctionId, uint256 startAt, uint256 expiresAt);
    event RoundClosing(uint256 indexed auctionId, uint256 expiresAt, uint256 hardCloseAt);
    event RoundKeeperSet(address indexed previousKeeper, address indexed newKeeper);
    event TermsScheduled(address warpDeposit, address protocolFeeRecipient, uint16 winnerShareBps, bytes32 policyHash);
    event TermsActivated(uint256 indexed auctionId, address warpDeposit, address protocolFeeRecipient, uint16 winnerShareBps, bytes32 policyHash);
    event Deposited(uint256 indexed auctionId, address indexed participant, uint256 amount, uint256 total);
    event Exited(uint256 indexed auctionId, address indexed participant, uint256 amount);
    event AuctionFinalized(uint256 indexed auctionId, address indexed winner, uint256 winningBid);
    event SentToWarp(uint256 indexed auctionId, uint256 amount, address warpDeposit);
    event FeeDeposited(uint256 indexed auctionId, uint256 grossAmount, uint256 winnerAmount, uint256 protocolAmount);
    event FeeClaimed(uint256 indexed auctionId, address indexed winner, uint256 amount);
    event ProtocolFeesClaimed(address indexed recipient, uint256 amount);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed nextOwner, uint256 readyAt);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ContractPaused(bool isPaused);
    event SurplusRecovered(address indexed token, address indexed recipient, uint256 amount);
    event AuctionExtended(uint256 indexed auctionId, uint256 newExpiresAt);
    event WinningBidReclaimed(uint256 indexed auctionId, address indexed winner, uint256 amount);
    event BidEvicted(uint256 indexed auctionId, address indexed bidder, uint256 amount, address indexed by);
    event RefundWithdrawn(address indexed bidder, uint256 amount);

    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier onlyRoundKeeper() { require(msg.sender == roundKeeper && msg.sender != address(0), "not round keeper"); _; }
    modifier nonReentrant() { require(entered == 0, "reentrant"); entered = 1; _; entered = 0; }
    modifier notPaused() { require(!isPaused, "paused"); _; }

    /// @param initialOwner Multisig that owns the auction from the first block (no EOA hand-off).
    constructor(address pndc, address rewardToken, Terms memory terms, address initialOwner) {
        require(pndc.code.length > 0 && rewardToken.code.length > 0, "invalid token");
        require(terms.warpDeposit.code.length > 0, "warp sink not a contract");
        require(initialOwner != address(0), "zero owner");
        warpSink = terms.warpDeposit;
        _validateTerms(terms);
        auctionToken = IERC20(pndc);
        feeToken = IERC20(rewardToken);
        owner = initialOwner;
        nextTerms = terms;
        isPaused = true;
    }
    function _validateTerms(Terms memory terms) internal view {
        require(terms.warpDeposit == warpSink && terms.warpDeposit != address(this), "invalid warp deposit");
        require(terms.protocolFeeRecipient != address(0) && terms.protocolFeeRecipient != address(this), "invalid fee recipient");
        require(terms.winnerShareBps <= 10_000 && terms.policyHash != bytes32(0), "invalid policy");
    }
    /// @notice A spawn round opened: start the next auction round, open-ended. Only after launch,
    /// while running, and once the previous round is finalized (rounds never overlap).
    function openRound() external onlyRoundKeeper notPaused {
        require(hasLaunched, "not launched");
        uint256 prev = currentAuctionId;
        require(prev == 0 || auctions[prev].finalized, "round in progress");
        uint256 id = prev + 1;
        currentAuctionId = id;
        auctions[id] = Auction(block.timestamp, OPEN_ENDED, false, address(0), 0, false);
        hardCloseAt[id] = OPEN_ENDED;
        auctionTerms[id] = nextTerms;
        emit AuctionStarted(id, block.timestamp, OPEN_ENDED);
        emit TermsActivated(id, nextTerms.warpDeposit, nextTerms.protocolFeeRecipient, nextTerms.winnerShareBps, nextTerms.policyHash);
    }
    /// @notice The spawn round is ending: the round ends CLOSING_WINDOW from now (exits lock at
    /// once; late bids extend it by SOFT_CLOSE_WINDOW, at most MAX_EXTENSION past that end).
    /// Once per round; finalize is permissionless after the end.
    function closeRound(uint256 expectedAuctionId) external onlyRoundKeeper notPaused {
        require(expectedAuctionId == currentAuctionId && expectedAuctionId != 0, "wrong auction");
        Auction storage a = auctions[expectedAuctionId];
        require(!a.finalized && a.expiresAt == OPEN_ENDED, "not open");
        a.expiresAt = block.timestamp + CLOSING_WINDOW;
        hardCloseAt[expectedAuctionId] = a.expiresAt + MAX_EXTENSION;
        emit RoundClosing(expectedAuctionId, a.expiresAt, hardCloseAt[expectedAuctionId]);
    }
    function setRoundKeeper(address keeper) external onlyOwner {
        require(keeper != address(0) && keeper != owner, "invalid keeper");
        emit RoundKeeperSet(roundKeeper, keeper);
        roundKeeper = keeper;
    }
    /// @notice Never accept a delayed transaction into a different round.
    function deposit(uint256 auctionId, uint256 amount, uint256 deadline) external notPaused nonReentrant {
        require(auctionId == currentAuctionId && auctionId != 0, "wrong auction");
        require(!auctions[auctionId].finalized, "auction ended");
        require(block.timestamp <= deadline && block.timestamp < auctions[auctionId].expiresAt, "auction ended");
        amount -= amount % ONE_BILLION;
        require(amount > 0, "amount zero");
        Position storage p = positions[auctionId][msg.sender];
        require(p.amount + amount >= MIN_BID, "below 1T minimum");
        if (!p.active) {
            if (participants[auctionId].length >= _maxParticipants()) _evictSmallest(auctionId, amount);
            p.index = participants[auctionId].length;
            p.active = true;
            participants[auctionId].push(msg.sender);
        }
        p.amount += amount;
        p.sequence = ++sequence;
        totalEscrowed += amount;
        _softClose(auctionId);
        _receiveExact(auctionToken, amount);
        emit Deposited(auctionId, msg.sender, amount, p.amount);
    }
    /// @dev Cap on active bidders per round; virtual only so tests can use a small cap.
    function _maxParticipants() internal pure virtual returns (uint256) { return MAX_PARTICIPANTS; }

    /// @dev Full round: the newcomer's bid must beat the smallest active bid, which is evicted
    /// and credited to `refunds`. Ties on the smallest amount evict the latest bidder (the one
    /// that loses ties at settlement). Bounded: one pass over at most MAX_PARTICIPANTS entries.
    function _evictSmallest(uint256 id, uint256 incoming) internal {
        address[] storage arr = participants[id];
        address loser;
        uint256 low = type(uint256).max;
        uint256 lowSeq;
        for (uint256 i; i < arr.length; ++i) {
            Position storage q = positions[id][arr[i]];
            if (q.amount < low || (q.amount == low && q.sequence > lowSeq)) {
                loser = arr[i]; low = q.amount; lowSeq = q.sequence;
            }
        }
        require(incoming > low, "bid below smallest");
        _removeParticipant(id, loser);
        refunds[loser] += low;
        emit BidEvicted(id, loser, low, msg.sender);
    }

    /// @dev Zeroes and swap-pops a participant. The caller accounts for the amount.
    function _removeParticipant(uint256 id, address who) internal returns (uint256 amount) {
        Position storage p = positions[id][who];
        amount = p.amount;
        p.amount = 0;
        p.active = false;
        address[] storage arr = participants[id];
        uint256 last = arr.length - 1;
        if (p.index != last) {
            address moved = arr[last];
            arr[p.index] = moved;
            positions[id][moved].index = p.index;
        }
        arr.pop();
    }

    /// @notice Pull the PNDC of bids evicted from full rounds. Works while paused.
    function withdrawRefund() external nonReentrant {
        uint256 amount = refunds[msg.sender];
        require(amount > 0, "nothing to withdraw");
        refunds[msg.sender] = 0;
        totalEscrowed -= amount;
        require(auctionToken.transfer(msg.sender, amount), "refund failed");
        emit RefundWithdrawn(msg.sender, amount);
    }

    /// @dev Any bid inside the soft-close window extends the end, capped at hardCloseAt.
    function _softClose(uint256 id) internal {
        Auction storage a = auctions[id];
        if (a.expiresAt == OPEN_ENDED || a.expiresAt - block.timestamp >= SOFT_CLOSE_WINDOW) return;
        uint256 extended = block.timestamp + SOFT_CLOSE_WINDOW;
        uint256 cap = hardCloseAt[id];
        if (extended > cap) extended = cap;
        if (extended > a.expiresAt) {
            a.expiresAt = extended;
            emit AuctionExtended(id, extended);
        }
    }
    function exit() external nonReentrant { _exit(currentAuctionId); }
    function exitAuction(uint256 id) external nonReentrant { _exit(id); }
    function _exit(uint256 id) internal {
        Position storage p = positions[id][msg.sender];
        require(p.active && p.amount > 0, "no position");
        Auction storage a = auctions[id];
        if (a.finalized) require(msg.sender != a.winner, "winner locked");
        else if (isPaused) {
            // The clock is frozen at pausedAt (unpausing gives the time back), so judge the
            // exit lock by the time that was left when the pause began.
            require(a.expiresAt > pausedAt, "await settlement");
            require(a.expiresAt - pausedAt > EXIT_LOCK_WINDOW, "exit locked");
        } else {
            require(block.timestamp < a.expiresAt, "await settlement");
            require(a.expiresAt - block.timestamp > EXIT_LOCK_WINDOW, "exit locked");
        }
        uint256 amount = _removeParticipant(id, msg.sender);
        totalEscrowed -= amount;
        require(auctionToken.transfer(msg.sender, amount), "refund failed");
        emit Exited(id, msg.sender, amount);
    }
    /// @notice At most MAX_PARTICIPANTS entries. Blocked while paused (the paused time is credited
    /// back on unpause), except after PAUSE_SETTLEMENT_DELAY of continuous pause.
    function finalize(uint256 expectedAuctionId) external nonReentrant {
        require(hasLaunched, "not launched");
        require(!isPaused || block.timestamp >= pausedAt + PAUSE_SETTLEMENT_DELAY, "paused");
        require(expectedAuctionId == currentAuctionId && expectedAuctionId != 0, "wrong auction");
        Auction storage a = auctions[expectedAuctionId];
        require(block.timestamp >= a.expiresAt, "not ended");
        require(!a.finalized, "already finalized");
        address[] storage arr = participants[expectedAuctionId];
        uint256 first = type(uint256).max;
        for (uint256 i; i < arr.length; ++i) {
            Position storage p = positions[expectedAuctionId][arr[i]];
            if (p.amount > a.winningBid || (p.amount == a.winningBid && p.sequence < first)) {
                a.winner = arr[i]; a.winningBid = p.amount; first = p.sequence;
            }
        }
        a.finalized = true;
        finalizedAt[expectedAuctionId] = block.timestamp;
        pausedClockAtFinalize[expectedAuctionId] = pausedClock();
        pauseLogAtFinalize[expectedAuctionId] = pauseLog.length;
        emit AuctionFinalized(expectedAuctionId, a.winner, a.winningBid);
        // The next round opens when the next spawn round does (openRound).
    }
    /// @notice Total paused seconds since launch, including the current pause.
    function pausedClock() public view returns (uint256) {
        return totalPausedTime + (isPaused && pausedAt != 0 ? block.timestamp - pausedAt : 0);
    }

    /// @notice sendToWarp works before this time, reclaimWinningBid from it on. It is
    /// finalizedAt + WARP_GRACE_PERIOD plus the time paused since finalize (capped at
    /// MAX_WARP_PAUSE_CREDIT). While paused it moves forward with the clock until the cap.
    /// Once the deadline has passed it is final: a pause that starts at or after it adds
    /// nothing, so the winner's escape, once open, stays open and sendToWarp stays closed.
    function warpDeadline(uint256 id) public view returns (uint256) {
        require(auctions[id].finalized, "not finalized");
        uint256 base = finalizedAt[id] + WARP_GRACE_PERIOD;
        uint256 c0 = pausedClockAtFinalize[id];
        uint256 i = pauseLogAtFinalize[id];
        uint256 end = i + MAX_WARP_PAUSES;
        for (uint256 n = pauseLog.length; i < n; ++i) {
            PauseStart memory p = pauseLog[i];
            // The deadline as it stood when this pause began (only earlier paused time counted).
            uint256 before = _capCredit(uint256(p.clock) - c0);
            if (i == end || p.at >= base + before) return base + before;
        }
        return base + _capCredit(pausedClock() - c0);
    }
    function _capCredit(uint256 credit) private pure returns (uint256) {
        return credit > MAX_WARP_PAUSE_CREDIT ? MAX_WARP_PAUSE_CREDIT : credit;
    }

    /// @notice Permissionless; only before warpDeadline(id). Mutually exclusive
    /// with reclaimWinningBid: before the deadline only this can move the stake, after it only the winner.
    function sendToWarp(uint256 id) external notPaused nonReentrant {
        Auction storage a = auctions[id];
        require(a.finalized, "not finalized");
        require(a.winner != address(0), "no winner");
        require(!a.sentToWarp, "already sent");
        require(!winnerReclaimed[id], "reclaimed");
        require(block.timestamp < warpDeadline(id), "warp window closed");
        uint256 amount = positions[id][a.winner].amount;
        require(amount > 0, "nothing to send");
        positions[id][a.winner].amount = 0;
        totalEscrowed -= amount;
        a.sentToWarp = true;
        address recipient = auctionTerms[id].warpDeposit;
        uint256 beforeBalance = auctionToken.balanceOf(recipient);
        require(auctionToken.transfer(recipient, amount), "warp transfer failed");
        require(auctionToken.balanceOf(recipient) == beforeBalance + amount, "inexact warp transfer");
        IWarpSink(recipient).notifyWarp(id, amount);
        emit SentToWarp(id, amount, recipient);
    }
    /// @notice Escape hatch: if the winning stake was not sent to warp by warpDeadline(id),
    /// the winner takes it back. Works while paused. Fees can never have been funded for such a
    /// round (depositFee requires a bridged lot), so the winner keeps no fee rights.
    function reclaimWinningBid(uint256 id) external nonReentrant {
        Auction storage a = auctions[id];
        require(a.finalized && msg.sender == a.winner && a.winner != address(0), "only winner");
        require(!a.sentToWarp && !winnerReclaimed[id], "already settled");
        require(block.timestamp >= warpDeadline(id), "grace period active");
        uint256 amount = positions[id][a.winner].amount;
        require(amount > 0, "nothing to reclaim");
        positions[id][a.winner].amount = 0;
        totalEscrowed -= amount;
        winnerReclaimed[id] = true;
        require(auctionToken.transfer(a.winner, amount), "reclaim failed");
        emit WinningBidReclaimed(id, a.winner, amount);
    }
    /// @notice Fund gross eligible fees; split is enforced by immutable round terms. Only for
    /// rounds whose PNDC was sent to warp AND bridged by the router. Winner reclaims (here or in
    /// the router) are only possible before bridging, so funded fees always belong to a round
    /// whose liquidity actually left for Solana.
    function depositFee(uint256 id, uint256 amount) external nonReentrant {
        require(amount > 0, "amount zero");
        require(auctions[id].finalized, "not finalized");
        require(auctions[id].winner != address(0), "no winner");
        require(auctions[id].sentToWarp, "not sent to warp");
        require(IWarpBridgeStatus(warpSink).bridged(id) != bytes32(0), "not bridged");
        Terms storage terms = auctionTerms[id];
        uint256 winnerAmount = (amount / 10_000) * terms.winnerShareBps
            + ((amount % 10_000) * terms.winnerShareBps) / 10_000;
        uint256 protocolAmount = amount - winnerAmount;
        feeVaults[id].funded += winnerAmount;
        protocolFees[terms.protocolFeeRecipient] += protocolAmount;
        totalFeeLiability += amount;
        _receiveExact(feeToken, amount);
        emit FeeDeposited(id, amount, winnerAmount, protocolAmount);
    }
    function claimFee(uint256 id) external nonReentrant {
        require(msg.sender == auctions[id].winner, "only winner");
        _claim(id);
    }
    /// @notice Gas may be sponsored; the reward can only reach the recorded winner.
    function claimFor(uint256 id) external nonReentrant { _claim(id); }
    function _claim(uint256 id) internal {
        FeeVault storage vault = feeVaults[id];
        uint256 amount = vault.funded - vault.claimed;
        require(amount > 0, "nothing to claim");
        vault.claimed += amount;
        totalFeeLiability -= amount;
        address winner = auctions[id].winner;
        require(feeToken.transfer(winner, amount), "claim failed");
        emit FeeClaimed(id, winner, amount);
    }
    function claimProtocolFees() external nonReentrant {
        uint256 amount = protocolFees[msg.sender];
        require(amount > 0, "nothing to claim");
        protocolFees[msg.sender] = 0;
        totalFeeLiability -= amount;
        require(feeToken.transfer(msg.sender, amount), "claim failed");
        emit ProtocolFeesClaimed(msg.sender, amount);
    }
    function _receiveExact(IERC20 token, uint256 amount) internal {
        uint256 beforeBalance = token.balanceOf(address(this));
        require(token.transferFrom(msg.sender, address(this), amount), "transfer failed");
        require(token.balanceOf(address(this)) == beforeBalance + amount, "inexact transfer");
    }
    function getFeeVault(uint256 id) external view returns (FeeVault memory) { return feeVaults[id]; }
    function getAuction(uint256 id) external view returns (Auction memory) { return auctions[id]; }
    function getPosition(uint256 id, address who) external view returns (uint256) { return positions[id][who].amount; }
    function participantCount(uint256 id) external view returns (uint256) { return participants[id].length; }
    function getParticipants(uint256 id) external view returns (address[] memory addrs, uint256[] memory amounts) {
        addrs = participants[id];
        amounts = new uint256[](addrs.length);
        for (uint256 i; i < addrs.length; ++i) amounts[i] = positions[id][addrs[i]].amount;
    }
    /// @notice OPEN_ENDED while the current round is open and not closing; 0 when there is none.
    function timeRemaining() external view returns (uint256) {
        uint256 id = currentAuctionId;
        if (id == 0 || auctions[id].finalized) return 0;
        uint256 end = auctions[id].expiresAt;
        if (end == OPEN_ENDED) return OPEN_ENDED;
        return block.timestamp < end ? end - block.timestamp : 0;
    }
    function scheduleTerms(Terms calldata terms) external onlyOwner {
        _validateTerms(terms);
        nextTerms = terms;
        emit TermsScheduled(terms.warpDeposit, terms.protocolFeeRecipient, terms.winnerShareBps, terms.policyHash);
    }
    function setPaused(bool paused) external onlyOwner {
        if (!paused && !hasLaunched) {
            // Launch: the first round opens with the next spawn round (openRound).
            hasLaunched = true;
        } else if (paused && !isPaused) {
            pausedAt = block.timestamp;
            pauseLog.push(PauseStart(uint64(block.timestamp), uint192(totalPausedTime)));
        } else if (!paused && isPaused && pausedAt != 0) {
            uint256 id = currentAuctionId;
            Auction storage a = auctions[id];
            // Only the part of the pause that overlapped this round (it may have started mid-pause).
            uint256 from = pausedAt > a.startAt ? pausedAt : a.startAt;
            uint256 lost = block.timestamp > from ? block.timestamp - from : 0;
            // An open-ended round needs no credit: it has no end yet (and must stay OPEN_ENDED).
            if (lost > 0 && id != 0 && !a.finalized && a.expiresAt != OPEN_ENDED) {
                a.expiresAt += lost;
                hardCloseAt[id] += lost;
                emit AuctionExtended(id, a.expiresAt);
            }
            totalPausedTime += block.timestamp - pausedAt;
            pausedAt = 0;
        }
        isPaused = paused;
        emit ContractPaused(paused);
    }
    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero");
        pendingOwner = newOwner;
        ownershipReadyAt = block.timestamp + OWNERSHIP_DELAY;
        emit OwnershipTransferStarted(owner, newOwner, ownershipReadyAt);
    }
    function acceptOwnership() external {
        require(msg.sender == pendingOwner && block.timestamp >= ownershipReadyAt, "ownership not ready");
        address previous = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        ownershipReadyAt = 0;
        emit OwnershipTransferred(previous, owner);
    }
    /// @notice Recovery can never consume refundable bids or funded fee liabilities.
    function recoverSurplus(IERC20 token, address recipient, uint256 amount) external onlyOwner nonReentrant {
        require(recipient != address(0) && amount > 0, "invalid recovery");
        uint256 reserved;
        if (address(token) == address(auctionToken)) reserved += totalEscrowed;
        if (address(token) == address(feeToken)) reserved += totalFeeLiability;
        uint256 balance = token.balanceOf(address(this));
        require(balance >= reserved && amount <= balance - reserved, "reserved funds");
        require(token.transfer(recipient, amount), "recovery failed");
        emit SurplusRecovered(address(token), recipient, amount);
    }
}
