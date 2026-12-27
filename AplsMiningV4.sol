// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title APLS Mining v4 — Genesis Badge holders mine APLS.
/// Design v4 (locked by Sapidin, 2026-11-29): identical mechanics to
/// v3, with the CLAIM gate raised on both knobs Sapidin set:
/// - CLAIM_MIN_APLS 500 -> 10,000 APLS held at claim time.
/// - NEW: the 10,000 APLS must have been held CONTINUOUSLY for
///   CLAIM_HOLD_DURATION (30 days) before a claim is allowed.
/// Everything else keeps the v3 mechanics, unchanged:
/// - ACTIVATION_FEE 0.0005 BNB (one-time, to treasury).
/// - CLAIM_FEE 0.0002 BNB (per claim, to treasury).
/// - Badge recognition: badges from BOTH the v2 and the v3 Genesis
///   Badge contracts count, so existing holders need no re-mint.
/// - Accrual is PER BADGE held, with NO APLS-balance gating: every
///   registered badge mines at the full rate from registration on.
/// - Accrued rewards are never forfeited by the claim hold
///   requirement — they wait in the contract until the miner
///   qualifies. Claims pay at most the pool balance; any shortfall
///   stays accrued for a later claim.
/// - Referral stays: a referrer earns referralBps (default 10%) of a
///   referred miner's claimed payout, credited to the referrer's
///   accrued balance and paid from the same pool — it never reduces
///   the miner's own payout.
/// - Rewards are paid from APLS transferred into this contract (the
///   pool). There is no minting here — APLS supply stays fixed.
/// - The owner (project deployer) can adjust the rate and pause
///   claims in an emergency, and can withdraw only the surplus above
///   outstanding accrued-but-unclaimed rewards.
///
/// Hold-duration tracking: the contract cannot watch balances
/// continuously, so `holdSince` is checkpointed at every interaction
/// that touches the miner (register, settle, claim) and through the
/// permissionless syncHoldOf() poke that ANYONE can call for any
/// address. Whenever a checkpoint observes a balance below
/// CLAIM_MIN_APLS, the timer resets to zero; the first checkpoint
/// that observes a balance at or above CLAIM_MIN_APLS (re)starts it.
/// A claim re-checkpoints and re-reads the live balance, so a miner
/// below the minimum at claim time can never claim.
interface IBadge {
    function balanceOf(address owner) external view returns (uint256);
}

interface IApls {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract AplsMiningV4 {
    IBadge public immutable badgeV2;
    IBadge public immutable badgeV3;
    IApls public immutable apls;
    /// @notice Receives the activation fees and claim fees (BNB).
    address public immutable treasury;
    address public owner;

    /// Minimum APLS balance a miner must hold to CLAIM rewards
    /// (10,000 APLS), held continuously for CLAIM_HOLD_DURATION.
    /// Accrual itself is not gated by this.
    uint256 public constant CLAIM_MIN_APLS = 10_000 ether;

    /// How long the CLAIM_MIN_APLS balance must have been held
    /// continuously (checkpointed) before a claim is allowed.
    uint256 public constant CLAIM_HOLD_DURATION = 30 days;

    /// One-time activation fee (BNB wei) paid on registration and
    /// forwarded in full to the treasury. Fixed: 0.0005 BNB.
    uint256 public constant ACTIVATION_FEE = 0.0005 ether;

    /// Per-claim fee (BNB wei), forwarded in full to the treasury.
    /// Fixed: 0.0002 BNB.
    uint256 public constant CLAIM_FEE = 0.0002 ether;

    /// APLS (in wei) earned per badge per day. Owner-adjustable so the
    /// emission can be tuned to the pool size and the number of badges.
    uint256 public ratePerBadgePerDay;

    bool public claimsPaused;

    struct Miner {
        uint256 accrued;     // settled, unclaimed APLS (wei)
        uint256 lastSettle;  // timestamp of the last settlement
        bool registered;
        address referrer;    // who brought this miner (zero = none)
        uint256 holdSince;   // first checkpoint at/above CLAIM_MIN_APLS (0 = timer not running)
    }

    /// Referral bonus, in basis points of a referred miner's claimed
    /// payout, credited to the referrer's accrued balance and paid from
    /// the same pool. Default 1000 = 10%. Owner-adjustable, hard-capped
    /// at 5000 (50%).
    uint256 public referralBps;

    mapping(address => Miner) public miners;
    uint256 public totalAccruedUnclaimed; // sum of all miners' accrued
    uint256 public totalClaimed;

    event Registered(address indexed user, address indexed referrer);
    event ActivationFeePaid(address indexed user, uint256 amount);
    event ClaimFeePaid(address indexed user, uint256 amount);
    event Settled(address indexed user, uint256 added, uint256 accrued);
    event Claimed(address indexed user, uint256 amount);
    event ReferralBonus(address indexed referrer, address indexed from, uint256 amount);
    event ReferralBpsSet(uint256 referralBps);
    event RateSet(uint256 ratePerBadgePerDay);
    event ClaimsPausedSet(bool paused);
    event OwnerSet(address indexed owner);
    event HoldSynced(address indexed user, uint256 holdSince);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(address badgeV2_, address badgeV3_, address apls_, uint256 ratePerBadgePerDay_, address treasury_) {
        require(badgeV2_ != address(0) && badgeV3_ != address(0) && apls_ != address(0) && treasury_ != address(0), "zero address");
        badgeV2 = IBadge(badgeV2_);
        badgeV3 = IBadge(badgeV3_);
        apls = IApls(apls_);
        treasury = treasury_;
        owner = msg.sender;
        ratePerBadgePerDay = ratePerBadgePerDay_;
        referralBps = 1000;
        emit RateSet(ratePerBadgePerDay_);
        emit ReferralBpsSet(referralBps);
    }

    /// @notice One-time registration. Requires holding at least one
    ///         badge (v2 or v3) and paying the exact one-time
    ///         activation fee (0.0005 BNB), which is forwarded in full
    ///         to the treasury. No APLS balance requirement.
    function register() external payable {
        _register(address(0));
    }

    /// @notice One-time registration through a referral link. The
    ///         referrer must already be a registered miner (so bonuses
    ///         always land on a real miner who can claim them) and
    ///         cannot be the registrant themself. Same activation fee.
    function registerWithReferrer(address referrer) external payable {
        require(referrer != msg.sender, "self referral");
        require(miners[referrer].registered, "referrer not registered");
        _register(referrer);
    }

    function _register(address referrer) internal {
        require(!miners[msg.sender].registered, "already registered");
        require(_countedBadges(msg.sender) > 0, "no badge");
        require(msg.value == ACTIVATION_FEE, "activation fee");
        (bool ok, ) = payable(treasury).call{value: msg.value}("");
        require(ok, "fee forward failed");
        miners[msg.sender] = Miner({accrued: 0, lastSettle: block.timestamp, registered: true, referrer: referrer, holdSince: 0});
        _syncHold(msg.sender);
        emit ActivationFeePaid(msg.sender, msg.value);
        emit Registered(msg.sender, referrer);
    }

    /// @notice Badges that count for mining: every badge the wallet
    ///         holds across the v2 and v3 badge contracts. No
    ///         APLS-balance cap.
    function _countedBadges(address user) internal view returns (uint256) {
        return badgeV2.balanceOf(user) + badgeV3.balanceOf(user);
    }

    /// @notice View: badges counted for `user` (v2 + v3).
    function countedBadges(address user) external view returns (uint256) {
        return _countedBadges(user);
    }

    /// @notice Checkpoint the hold timer for `user` against their live
    ///         APLS balance: at/above CLAIM_MIN_APLS starts the timer
    ///         if it is not running; below it resets the timer to 0.
    function _syncHold(address user) internal {
        Miner storage m = miners[user];
        if (!m.registered) return;
        if (apls.balanceOf(user) >= CLAIM_MIN_APLS) {
            if (m.holdSince == 0) {
                m.holdSince = block.timestamp;
                emit HoldSynced(user, m.holdSince);
            }
        } else if (m.holdSince != 0) {
            m.holdSince = 0;
            emit HoldSynced(user, 0);
        }
    }

    /// @notice Checkpoint your own hold timer against your live balance.
    function syncHold() external {
        _syncHold(msg.sender);
    }

    /// @notice Permissionless checkpoint of any miner's hold timer —
    ///         anyone can pin a balance dip the moment it is visible.
    function syncHoldOf(address user) external {
        _syncHold(user);
    }

    /// @notice View: hold state for `user` — live balance, timer start,
    ///         the earliest timestamp a claim can pass the hold gate,
    ///         and whether the gate passes right now.
    function holdStatus(address user) external view returns (uint256 balance, uint256 holdSince, uint256 claimableFrom, bool eligible) {
        Miner storage m = miners[user];
        balance = apls.balanceOf(user);
        holdSince = m.holdSince;
        if (holdSince == 0 || balance < CLAIM_MIN_APLS) {
            return (balance, holdSince, 0, false);
        }
        claimableFrom = holdSince + CLAIM_HOLD_DURATION;
        eligible = block.timestamp >= claimableFrom;
    }

    /// @notice Accrual for `user` over [from, to) at the current counted
    ///         badge count and rate.
    function _accrual(address user, uint256 from, uint256 to) internal view returns (uint256) {
        if (to <= from) return 0;
        uint256 counted = _countedBadges(user);
        if (counted == 0) return 0;
        return (ratePerBadgePerDay * counted * (to - from)) / 1 days;
    }

    /// @notice Settles accrual up to now for `user` and returns the total
    ///         settled-but-unclaimed amount. Also checkpoints the
    ///         hold timer against the live balance.
    function _settle(address user) internal returns (uint256) {
        Miner storage m = miners[user];
        if (!m.registered) return 0;
        uint256 added = _accrual(user, m.lastSettle, block.timestamp);
        m.lastSettle = block.timestamp;
        if (added > 0) {
            m.accrued += added;
            totalAccruedUnclaimed += added;
            emit Settled(user, added, m.accrued);
        }
        _syncHold(user);
        return m.accrued;
    }

    /// @notice View: total claimable for `user` if settled now.
    function pendingOf(address user) external view returns (uint256) {
        Miner storage m = miners[user];
        if (!m.registered) return 0;
        return m.accrued + _accrual(user, m.lastSettle, block.timestamp);
    }

    /// @notice Claim all settled rewards. Requires holding at least
    ///         CLAIM_MIN_APLS APLS, held continuously (checkpointed)
    ///         for CLAIM_HOLD_DURATION, and paying the exact CLAIM_FEE
    ///         (BNB), forwarded in full to the treasury. Pays at most
    ///         the pool balance; any shortfall stays accrued for a
    ///         later claim.
    function claim() external payable returns (uint256 paid) {
        require(!claimsPaused, "claims paused");
        require(msg.value == CLAIM_FEE, "claim fee");
        _syncHold(msg.sender);
        require(apls.balanceOf(msg.sender) >= CLAIM_MIN_APLS, "hold 10,000 APLS to claim");
        Miner storage m = miners[msg.sender];
        require(m.holdSince != 0 && block.timestamp - m.holdSince >= CLAIM_HOLD_DURATION, "hold period incomplete");
        uint256 amount = _settle(msg.sender);
        require(amount > 0, "nothing to claim");
        uint256 pool = apls.balanceOf(address(this));
        paid = amount > pool ? pool : amount;
        require(paid > 0, "pool empty");
        miners[msg.sender].accrued = amount - paid;
        totalAccruedUnclaimed -= paid;
        totalClaimed += paid;
        // Referral bonus: a share of every real payout is credited to
        // the referrer's accrued balance, claimable by the referrer
        // through their own claim() and paid from the same pool.
        address referrer = miners[msg.sender].referrer;
        if (referrer != address(0) && referralBps > 0) {
            uint256 bonus = (paid * referralBps) / 10_000;
            if (bonus > 0) {
                miners[referrer].accrued += bonus;
                totalAccruedUnclaimed += bonus;
                emit ReferralBonus(referrer, msg.sender, bonus);
            }
        }
        (bool ok, ) = payable(treasury).call{value: msg.value}("");
        require(ok, "fee forward failed");
        emit ClaimFeePaid(msg.sender, msg.value);
        require(apls.transfer(msg.sender, paid), "transfer failed");
        emit Claimed(msg.sender, paid);
    }

    // ---- owner operations -------------------------------------------------

    function setRate(uint256 ratePerBadgePerDay_) external onlyOwner {
        ratePerBadgePerDay = ratePerBadgePerDay_;
        emit RateSet(ratePerBadgePerDay_);
    }

    function setReferralBps(uint256 referralBps_) external onlyOwner {
        require(referralBps_ <= 5000, "bonus too high");
        referralBps = referralBps_;
        emit ReferralBpsSet(referralBps_);
    }

    function setClaimsPaused(bool paused) external onlyOwner {
        claimsPaused = paused;
        emit ClaimsPausedSet(paused);
    }

    function setOwner(address owner_) external onlyOwner {
        require(owner_ != address(0), "zero address");
        owner = owner_;
        emit OwnerSet(owner_);
    }

    /// @notice Withdraw only the surplus: pool minus outstanding accrued
    /// rewards always stays in the contract for miners.
    function withdrawSurplus(address to, uint256 amount) external onlyOwner {
        uint256 pool = apls.balanceOf(address(this));
        require(pool > totalAccruedUnclaimed, "no surplus");
        require(amount <= pool - totalAccruedUnclaimed, "exceeds surplus");
        require(apls.transfer(to, amount), "transfer failed");
    }
}
