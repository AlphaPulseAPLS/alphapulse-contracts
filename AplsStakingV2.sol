// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title APLS Staking V2 — stake APLS, earn APLS.
/// Identical to AplsStaking v1 (0x11686c582fCcc3f3703ec7639BE17A170098F006)
/// EXCEPT one fix, made after the 2026-12-02 v1 notify incident:
///
/// v1 flaw: rewardSurplus() returned (balance - totalStaked) and did NOT
/// reserve the rewards already committed to the live round. A repeated
/// notifyRewardAmount() call therefore passed the surplus check again
/// and rolled the emission rate up (v1 was notified 3x for the same
/// 10,000 APLS, rate ~3x intended, pool draining in ~30 instead of 90
/// days).
///
/// v2 fix: rewardSurplus() subtracts the live round's committed but not
/// yet distributed rewards (rewardRate * seconds remaining until
/// periodFinish) on top of totalStaked. After a correct notify, the
/// surplus is ~0, so any duplicate or excess notify reverts. A genuine
/// top-up (fresh APLS transferred in first) still works: only the fresh
/// uncommitted amount counts as surplus, and the rollover math in
/// notifyRewardAmount() is unchanged from v1.
///
/// Everything else is byte-for-byte the v1 design:
/// - Single-token staking: stake APLS, rewards are paid in APLS from a
///   reward pool the owner funds by transferring APLS into this contract
///   and calling notifyRewardAmount(). No minting — supply stays fixed.
/// - Rewards follow the standard reward-per-token accumulator pattern:
///   a fixed emission (rewardRate per second) is split pro-rata across
///   all stakers for DURATION (90 days) per funding round.
/// - No lock-up: principal can be withdrawn at any time; rewards stop
///   accruing on the withdrawn part immediately. Accrued rewards are
///   never forfeited by withdrawing.
/// - MIN_STAKE keeps dust accounts out (100 APLS per stake call).
/// - The owner (project deployer) can pause NEW stakes in an emergency
///   (withdrawals and reward claims always stay open) and can recover
///   only NON-APLS tokens sent here by mistake — staked principal and
///   the undistributed reward pool can never be withdrawn by the owner.
/// - notifyRewardAmount() reverts if the notified reward exceeds the
///   contract's APLS surplus above staked principal AND committed
///   rewards, so a round can never promise rewards the contract does
///   not actually hold.
///
/// Rollout (Sapidin's decision, 2026-12-03, "Opsi 2"): deploy now,
/// start PAUSED and UNFUNDED; the 10,000 APLS round-1 funding moves in
/// only after the v1 drain recovery completes (~2027-01-01).
interface IApls {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract AplsStakingV2 {
    IApls public immutable apls;
    address public owner;

    uint256 public constant DURATION = 90 days;
    uint256 public constant MIN_STAKE = 100 ether; // 100 APLS (18 decimals)

    uint256 public totalStaked;
    uint256 public rewardRate; // APLS per second, in wei
    uint256 public periodFinish;
    uint256 public lastUpdateTime;
    uint256 public rewardPerTokenStored;
    bool public stakePaused;

    mapping(address => uint256) public stakedOf;
    mapping(address => uint256) public rewards; // accrued, unclaimed
    mapping(address => uint256) public userRewardPerTokenPaid;

    bool private _locked;

    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 amount);
    event RewardAdded(uint256 reward, uint256 periodFinish);
    event StakePaused(bool paused);

    modifier onlyOwner() {
        require(msg.sender == owner, "only owner");
        _;
    }

    modifier nonReentrant() {
        require(!_locked, "reentrant");
        _locked = true;
        _;
        _locked = false;
    }

    modifier updateReward(address account) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
        _;
    }

    constructor(address apls_) {
        require(apls_ != address(0), "apls=0");
        apls = IApls(apls_);
        owner = msg.sender;
    }

    // ---------- views ----------

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalStaked == 0) return rewardPerTokenStored;
        uint256 elapsed = lastTimeRewardApplicable() - lastUpdateTime;
        return rewardPerTokenStored + (elapsed * rewardRate * 1e18) / totalStaked;
    }

    function earned(address account) public view returns (uint256) {
        uint256 rpt = rewardPerToken();
        return (stakedOf[account] * (rpt - userRewardPerTokenPaid[account])) / 1e18 + rewards[account];
    }

    /// @notice APLS held by this contract above all obligations: staked
    /// principal PLUS the live round's committed-but-undistributed
    /// rewards. Only a genuinely uncommitted balance counts as surplus.
    /// (v2 fix — v1 did not reserve committed rewards, so a repeated
    /// notifyRewardAmount() could promise the same pool twice.)
    function rewardSurplus() public view returns (uint256) {
        uint256 bal = apls.balanceOf(address(this));
        uint256 committed = totalStaked;
        if (block.timestamp < periodFinish) {
            committed += rewardRate * (periodFinish - block.timestamp);
        }
        return bal > committed ? bal - committed : 0;
    }

    // ---------- user actions ----------

    function stake(uint256 amount) external nonReentrant updateReward(msg.sender) {
        require(!stakePaused, "stake paused");
        require(amount >= MIN_STAKE, "below min stake");
        totalStaked += amount;
        stakedOf[msg.sender] += amount;
        require(apls.transferFrom(msg.sender, address(this), amount), "transferFrom failed");
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant updateReward(msg.sender) {
        require(amount > 0, "amount=0");
        require(stakedOf[msg.sender] >= amount, "insufficient stake");
        totalStaked -= amount;
        stakedOf[msg.sender] -= amount;
        require(apls.transfer(msg.sender, amount), "transfer failed");
        emit Withdrawn(msg.sender, amount);
    }

    function claimReward() public nonReentrant updateReward(msg.sender) {
        uint256 reward = rewards[msg.sender];
        require(reward > 0, "no rewards");
        rewards[msg.sender] = 0;
        require(apls.transfer(msg.sender, reward), "transfer failed");
        emit RewardPaid(msg.sender, reward);
    }

    /// @notice Withdraw the full stake and claim all accrued rewards.
    function exit() external {
        if (stakedOf[msg.sender] > 0) withdraw(stakedOf[msg.sender]);
        if (rewards[msg.sender] > 0) claimReward();
    }

    // ---------- owner actions ----------

    /// @notice Start (or roll over) a 90-day emission round. The reward
    /// APLS must already sit in this contract (see rewardSurplus()).
    function notifyRewardAmount(uint256 reward) external onlyOwner updateReward(address(0)) {
        require(reward > 0, "reward=0");
        require(reward <= rewardSurplus(), "reward exceeds surplus");
        if (block.timestamp >= periodFinish) {
            rewardRate = reward / DURATION;
        } else {
            uint256 remaining = periodFinish - block.timestamp;
            uint256 leftover = remaining * rewardRate;
            rewardRate = (reward + leftover) / DURATION;
        }
        require(rewardRate > 0, "rate=0");
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + DURATION;
        emit RewardAdded(reward, periodFinish);
    }

    function setStakePaused(bool paused) external onlyOwner {
        stakePaused = paused;
        emit StakePaused(paused);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "owner=0");
        owner = newOwner;
    }

    /// @notice Recover NON-APLS tokens sent here by mistake. APLS can
    /// never be recovered this way — principal and rewards stay locked
    /// to their owners' claims.
    function recoverForeign(address token, uint256 amount) external onlyOwner {
        require(token != address(apls), "cannot recover APLS");
        require(IApls(token).transfer(owner, amount), "transfer failed");
    }
}
