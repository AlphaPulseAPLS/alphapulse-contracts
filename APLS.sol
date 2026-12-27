// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/* =========================================================================
   AlphaPulse (APLS) · Fair-mint BEP-20 on BNB Smart Chain, paid in USDT.
   Pattern adapted from the verified BNBbaby sale contract (Sourcify),
   with parameters set by the project owner on 2026-11-02.

   - 10,000 shares in total, 10,000 APLS per share (presale allocation
     100,000,000 APLS; hard supply cap 180,000,000 APLS incl. LP reserve
     and the buyer-bonus reserve).
   - No free shares. Instead, every wallet that buys at least 1 paid
     share receives a one-time buyer bonus of 1,000 APLS (added
     automatically on its first paid mint; claimable later via mint(0)
     if not yet claimed). Max 10 paid shares per wallet. 1 USDT per
     paid share.
   - Phase 1 (from deploy until publicPhaseStart): only Agent ID wallets
     can mint at all. Phase 2 (after publicPhaseStart): anyone can buy
     paid shares; the buyer bonus follows the purchase, not the ID.
   - 30% of each payment goes to the treasury in the same tx; 70% is held
     for liquidity.
   - Pool (PancakeSwap V2, APLS/USDT) is created at deploy. It opens when
     all 10,000 shares are minted, or anyone can open it after the
     deadline. It is seeded with all held USDT plus 7,000 APLS per PAID
     share (open price = mint price). LP tokens go to 0xdead.
   - Tokens cannot be transferred until the pool opens.
   - No owner, no admin, no tax, no upgrade.
   ========================================================================= */

interface IAgentID { function balanceOf(address) external view returns (uint256); }
interface IRouter { function factory() external view returns (address); }
interface IFactory { function createPair(address, address) external returns (address); }
interface IPair { function mint(address to) external returns (uint256); }

contract AlphaPulseToken is ERC20 {
    uint256 public constant MAX_SUPPLY = 180_000_000e18;
    address public immutable minter;
    bool public tradingOpen;
    constructor(address minter_) ERC20("AlphaPulse", "APLS") { minter = minter_; }
    function mint(address to, uint256 amt) external {
        require(msg.sender == minter, "only minter");
        require(totalSupply() + amt <= MAX_SUPPLY, "max supply");
        _mint(to, amt);
    }
    function openTrading() external { require(msg.sender == minter, "only minter"); tradingOpen = true; }
    function _update(address from, address to, uint256 v) internal override {
        if (!tradingOpen && from != address(0) && to != address(0)) revert("locked until pool opens");
        super._update(from, to, v);
    }
}

contract AlphaPulseSale is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_SHARES         = 10_000;
    uint256 public constant PAID_PER_WALLET    = 10;
    uint256 public constant PRICE              = 1e18;          // 1 USDT (BSC USDT has 18 decimals)
    uint256 public constant TOKENS_PER_SHARE   = 10_000e18;
    uint256 public constant BONUS_TOKENS       = 1_000e18;      // one-time bonus for wallets that bought >= 1 share
    uint256 public constant LP_TOKENS_PER_PAID = 7_000e18;
    uint256 public constant LP_BPS             = 7000;          // 70% to liquidity, 30% to treasury
    address public constant DEAD               = 0x000000000000000000000000000000000000dEaD;

    AlphaPulseToken public immutable token;
    IERC20          public immutable usdt;
    IAgentID        public immutable agentId;
    IPair           public immutable pair;
    address         public immutable treasury;
    uint256         public immutable publicPhaseStart;
    uint256         public immutable deadline;

    uint256 public sharesMinted;
    uint256 public paidShares;
    uint256 public bonusesClaimed;
    bool    public poolOpen;
    mapping(address => uint256) public mintedBy;   // paid shares per wallet
    mapping(address => uint256) public paidBy;     // paid shares only
    mapping(address => bool)    public bonusClaimed;

    event Minted(address indexed user, uint256 paidShares, uint256 bonus, uint256 cost, uint256 tokensOut);
    event PoolOpened(address pair, uint256 usdtIn, uint256 tokenIn);

    constructor(address usdt_, address agentId_, address router_, address treasury_, uint256 phase1Duration_, uint256 duration_) {
        require(usdt_ != address(0) && agentId_ != address(0) && treasury_ != address(0), "args");
        require(duration_ > 0 && duration_ <= 30 days, "duration");
        require(phase1Duration_ > 0 && phase1Duration_ < duration_, "phase1");
        usdt = IERC20(usdt_); agentId = IAgentID(agentId_); treasury = treasury_;
        publicPhaseStart = block.timestamp + phase1Duration_;
        deadline = block.timestamp + duration_;
        token = new AlphaPulseToken(address(this));
        pair = IPair(IFactory(IRouter(router_).factory()).createPair(address(token), usdt_));
    }

    // ---- views ----
    function mintingOpen() public view returns (bool) { return !poolOpen && block.timestamp < deadline; }
    function agentPhase() public view returns (bool) { return block.timestamp < publicPhaseStart; }
    function hasAgentId(address u) public view returns (bool) { return agentId.balanceOf(u) > 0; }
    function bonusAvailable(address u) public view returns (bool) {
        return !bonusClaimed[u] && paidBy[u] > 0;
    }
    function quote(uint256 paid) external pure returns (uint256) { return paid * PRICE; }
    function paidRemainingFor(address u) external view returns (uint256) { return PAID_PER_WALLET - paidBy[u]; }

    // ---- mint ----
    /// Buy `paid` paid shares (0..10 per wallet). A wallet that has bought at
    /// least 1 paid share earns a one-time bonus of BONUS_TOKENS, added
    /// automatically on its first paid mint; mint(0) claims only the bonus
    /// for a wallet that already bought and has not claimed it yet.
    /// Phase 1: Agent ID required for any mint. Phase 2: paid shares open to all.
    function mint(uint256 paid) external nonReentrant {
        require(mintingOpen(), "minting closed");
        if (agentPhase()) {
            require(hasAgentId(msg.sender), "Agent ID required in phase 1");
        }
        require(paidBy[msg.sender] + paid <= PAID_PER_WALLET, "wallet quota");
        require(sharesMinted + paid <= MAX_SHARES, "sold out");
        uint256 bonus = (!bonusClaimed[msg.sender] && paidBy[msg.sender] + paid >= 1) ? 1 : 0;
        require(paid > 0 || bonus == 1, "nothing to mint");

        uint256 cost = paid * PRICE;
        mintedBy[msg.sender] += paid;
        paidBy[msg.sender] += paid;
        sharesMinted += paid;
        paidShares += paid;
        if (bonus == 1) { bonusClaimed[msg.sender] = true; bonusesClaimed += 1; }

        if (cost > 0) {
            usdt.safeTransferFrom(msg.sender, address(this), cost);
            usdt.safeTransfer(treasury, cost - cost * LP_BPS / 10_000);
        }
        uint256 out = TOKENS_PER_SHARE * paid + BONUS_TOKENS * bonus;
        token.mint(msg.sender, out);
        emit Minted(msg.sender, paid, bonus, cost, out);

        if (sharesMinted == MAX_SHARES) _openPool();
    }

    /// Anyone can open the pool after the deadline if it did not fill.
    function openPool() external nonReentrant {
        require(!poolOpen, "already open");
        require(block.timestamp >= deadline, "too early");
        _openPool();
    }

    function _openPool() internal {
        poolOpen = true;
        uint256 u = usdt.balanceOf(address(this));
        uint256 t = paidShares * LP_TOKENS_PER_PAID;
        uint256 room = token.MAX_SUPPLY() - token.totalSupply();
        if (t > room) t = room;
        if (u > 0 && t > 0) {
            token.mint(address(pair), t);
            usdt.safeTransfer(address(pair), u);
            pair.mint(DEAD);                       // LP burned; tolerant of donations to the pair
        } else {
            u = 0; t = 0;                          // no paid shares: skip liquidity, just open trading
        }
        token.openTrading();
        emit PoolOpened(address(pair), u, t);
    }
}
