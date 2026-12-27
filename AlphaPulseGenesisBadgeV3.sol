// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Minimal ERC-721 read interface, used for the Agent ID gate
///         and for reading the previous (v2) badge contract.
/// @dev    VERIFIED on-chain (2026-11-11): the Binance Agent ID registry
///         is the SPACE ID Agent ID ERC-721 at
///         0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F (name() "SPACE ID
///         Agent ID", symbol() "AI"). The gate is the plain ERC-721
///         check balanceOf(account) > 0: holding any Agent ID NFT
///         means the wallet is an Agent ID wallet. See BUILD-NOTES.md.
interface IERC721View {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

/// @notice Minimal ERC-20 read interface (only what the gates need).
interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Minimal ERC-721 receiver interface for safe transfers.
interface IERC721Receiver {
    function onERC721Received(
        address operator,
        address from,
        uint256 tokenId,
        bytes calldata data
    ) external returns (bytes4);
}

/// @title  AlphaPulse Genesis Badge (APGB) — v3
/// @notice Continuation of the Genesis Badge after the v3 scheme
///         (locked by Sapidin 2026-11-15, deployment approved
///         2026-11-16). One badge per wallet for Binance Agent ID
///         wallets. The first FREE_LIMIT badges ACROSS BOTH badge
///         contracts (v2 + v3 totals) mint free; from badge
///         FREE_LIMIT+1 on, minting costs exactly PAID_PRICE
///         (0.002 BNB), forwarded in full to the treasury (Wallet1)
///         in the same transaction — this contract never holds funds.
///         Wallets that already hold a v2 badge are recognized as
///         badge holders by the v3 Mining contract and CANNOT mint
///         again here (no re-mint). Metadata and artwork are fully
///         on-chain (base64 JSON + inline SVG) — no external hosting.
///
///         Design constraints (by spec):
///         - Self-contained: no imports, no proxy, no upgrade path.
///         - Owner powers are limited to setMintOpen(bool) and a
///           one-time setRegistry(address) fix. The owner mints only
///           under the same rules as everyone else.
///         - Minting uses a plain internal mint WITHOUT the ERC-721
///           receiver callback, so smart/agent wallets that do not
///           implement IERC721Receiver are not locked out; the minter
///           is always msg.sender, so there is no wrong-recipient risk.
contract AlphaPulseGenesisBadgeV3 {
    // ------------------------------------------------------------- ERC-721
    string public name;
    string public symbol;

    mapping(uint256 => address) private _owners;
    mapping(address => uint256) private _balances;
    mapping(uint256 => address) private _tokenApprovals;
    mapping(address => mapping(address => bool)) private _operatorApprovals;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);

    // ------------------------------------------------------------ badge state
    /// @notice Global cap across v2 + v3 badges (the v2 cap, kept).
    uint256 public constant MAX_SUPPLY = 10_000;
    /// @notice Price of a badge once the global free limit is reached:
    ///         exactly 0.002 BNB, forwarded to the treasury at mint.
    uint256 public constant PAID_PRICE = 0.002 ether;
    /// @notice APLS balance that marks a badge as a Founder badge:
    ///         1 presale share = 10,000 APLS (18 decimals).
    uint256 public constant FOUNDER_APLS_BALANCE = 10_000 ether;

    address public owner;
    bool public mintOpen;
    uint256 public totalMinted;

    /// @notice The v2 Genesis Badge contract. Its holders are
    ///         recognized (they cannot mint here, and the v3 Mining
    ///         contract counts their v2 badges), and its totalSupply
    ///         counts toward the global free limit and cap.
    address public immutable prevBadge;
    /// @notice Receives paid-tier mint proceeds (BNB), forwarded in
    ///         full at mint time. Wallet1, as with every APLS fee.
    address public immutable treasury;
    /// @notice Global number of badges (v2 + v3 combined) that mint
    ///         free. Set at deployment (500 in production) and
    ///         verified by the deploy script's on-chain read-backs.
    uint256 public immutable freeLimit;

    /// @notice Agent ID registry (the SPACE ID Agent ID ERC-721,
    ///         0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F on BSC);
    ///         address(0) disables the Agent ID gate. The gate is a
    ///         balanceOf(wallet) > 0 check against this contract.
    address public agentRegistry;
    /// @notice True once the registry has been set to a non-zero address
    ///         (in the constructor or via the one-time setRegistry fix).
    bool public registryFinalized;

    /// @notice APLS token used for the balance gate and the Founder mark.
    address public immutable aplsToken;
    /// @notice Minimum APLS balance (raw, 18 decimals) required to mint;
    ///         0 disables the APLS gate. The Founder mark is independent
    ///         of this value and is always evaluated.
    uint256 public immutable minAplsBalance;

    mapping(address => bool) public hasMinted;

    /// @notice Referral system: a mint via mintWithReferrer(address)
    ///         records who brought the minter. Purely informational on
    ///         the badge itself — referralCount is public proof of
    ///         outreach, and the APLS Mining contract pays the actual
    ///         referral bonus. A zero or self referrer records nothing.
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referralCount;

    /// @notice founderBadge[tokenId] is true if the minter held at least
    ///         FOUNDER_APLS_BALANCE APLS at mint time. Set once at mint,
    ///         never changes afterwards (even if the badge is transferred
    ///         or the APLS balance later drops).
    mapping(uint256 => bool) public founderBadge;

    event Minted(address indexed minter, uint256 indexed tokenId, bool founder);
    event PaidMint(address indexed minter, uint256 amount);
    event Referred(address indexed minter, address indexed referrer);
    event MintOpenSet(bool open);
    event RegistrySet(address indexed registry);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    /// @param registry_      Agent ID registry address (SPACE ID Agent ID
    ///                       ERC-721 on BSC); address(0) leaves the Agent
    ///                       ID gate disabled (owner may fix it once via
    ///                       setRegistry).
    /// @param aplsToken_     APLS token contract (0x799f...2242 on BSC).
    /// @param minApls_       Minimum APLS balance to mint, raw units;
    ///                       0 disables the APLS gate.
    /// @param prevBadge_     The v2 Genesis Badge contract address.
    /// @param treasury_      Wallet1 — receives paid-tier mint proceeds.
    /// @param freeLimit_     Global free-mint limit across v2 + v3
    ///                       (500 in production).
    constructor(
        address registry_,
        address aplsToken_,
        uint256 minApls_,
        address prevBadge_,
        address treasury_,
        uint256 freeLimit_
    ) {
        require(prevBadge_ != address(0), "zero prev badge");
        require(treasury_ != address(0), "zero treasury");
        require(freeLimit_ > 0 && freeLimit_ <= MAX_SUPPLY, "bad free limit");
        name = "AlphaPulse Genesis Badge";
        symbol = "APGB";
        owner = msg.sender;
        aplsToken = aplsToken_;
        minAplsBalance = minApls_;
        prevBadge = prevBadge_;
        treasury = treasury_;
        freeLimit = freeLimit_;
        agentRegistry = registry_;
        registryFinalized = registry_ != address(0);
        // mintOpen starts false: the owner opens minting explicitly.
    }

    // ------------------------------------------------------------ owner ops
    /// @notice Open or close minting.
    function setMintOpen(bool open_) external onlyOwner {
        mintOpen = open_;
        emit MintOpenSet(open_);
    }

    /// @notice One-time fix for the Agent ID registry address, for the
    ///         case where the badge was deployed with the zero
    ///         placeholder. Usable only while no non-zero registry has
    ///         been set yet; afterwards the registry is locked forever.
    ///         (The launch config presets the verified SPACE ID registry
    ///         in the constructor, which finalizes it immediately and
    ///         makes this function unusable — by design.)
    function setRegistry(address registry_) external onlyOwner {
        require(!registryFinalized, "registry locked");
        require(registry_ != address(0), "zero registry");
        agentRegistry = registry_;
        registryFinalized = true;
        emit RegistrySet(registry_);
    }

    // ---------------------------------------------------------------- views
    /// @notice Total badges in existence across v2 + v3.
    function globalTotalMinted() public view returns (uint256) {
        return IERC721View(prevBadge).totalSupply() + totalMinted;
    }

    /// @notice True while the next mint is still inside the free limit.
    function freeTierActive() public view returns (bool) {
        return globalTotalMinted() < freeLimit;
    }

    // ---------------------------------------------------------------- mint
    /// @notice Mint — one badge per wallet, while minting is open and
    ///         the global cap remains. Free while the global total is
    ///         below freeLimit (send exactly 0); afterwards costs
    ///         exactly PAID_PRICE (0.002 BNB), forwarded in full to the
    ///         treasury. Subject to the Agent ID gate (if a registry is
    ///         set) and the APLS balance gate (if minAplsBalance > 0).
    ///         Wallets already holding a v2 badge cannot mint.
    ///         Records the Founder mark from the minter's APLS balance
    ///         at this moment.
    function mint() external payable {
        _mintBadge(address(0));
    }

    /// @notice Mint through a referral link: identical rules to mint(),
    ///         plus the referrer is recorded on-chain.
    function mintWithReferrer(address referrer) external payable {
        _mintBadge(referrer);
    }

    function _mintBadge(address referrer) internal {
        require(mintOpen, "minting closed");
        require(!hasMinted[msg.sender], "already minted");
        require(
            IERC721View(prevBadge).balanceOf(msg.sender) == 0,
            "v2 badge already held"
        );
        uint256 globalTotal = globalTotalMinted();
        require(globalTotal < MAX_SUPPLY, "sold out");

        if (globalTotal < freeLimit) {
            require(msg.value == 0, "free tier: send 0");
        } else {
            require(msg.value == PAID_PRICE, "badge price: 0.002 BNB");
        }

        if (agentRegistry != address(0)) {
            require(
                IERC721View(agentRegistry).balanceOf(msg.sender) > 0,
                "no Agent ID"
            );
        }

        uint256 aplsBal = aplsToken != address(0)
            ? IERC20(aplsToken).balanceOf(msg.sender)
            : 0;
        if (minAplsBalance > 0) {
            require(aplsBal >= minAplsBalance, "APLS balance too low");
        }

        uint256 tokenId = ++totalMinted;
        hasMinted[msg.sender] = true;

        if (referrer != address(0) && referrer != msg.sender) {
            referrerOf[msg.sender] = referrer;
            referralCount[referrer] += 1;
            emit Referred(msg.sender, referrer);
        }
        bool founder = aplsBal >= FOUNDER_APLS_BALANCE;
        founderBadge[tokenId] = founder;

        _balances[msg.sender] += 1;
        _owners[tokenId] = msg.sender;
        emit Transfer(address(0), msg.sender, tokenId);
        emit Minted(msg.sender, tokenId, founder);

        if (msg.value > 0) {
            (bool ok, ) = payable(treasury).call{value: msg.value}("");
            require(ok, "fee forward failed");
            emit PaidMint(msg.sender, msg.value);
        }
    }

    // ------------------------------------------------------- ERC-721 reads
    function totalSupply() external view returns (uint256) {
        return totalMinted;
    }

    function balanceOf(address account) external view returns (uint256) {
        require(account != address(0), "zero address");
        return _balances[account];
    }

    function ownerOf(uint256 tokenId) public view returns (address) {
        address o = _owners[tokenId];
        require(o != address(0), "nonexistent token");
        return o;
    }

    function getApproved(uint256 tokenId) public view returns (address) {
        require(_owners[tokenId] != address(0), "nonexistent token");
        return _tokenApprovals[tokenId];
    }

    function isApprovedForAll(address account, address operator) public view returns (bool) {
        return _operatorApprovals[account][operator];
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return
            interfaceId == 0x01ffc9a7 || // ERC-165
            interfaceId == 0x80ac58cd || // ERC-721
            interfaceId == 0x5b5e139f;   // ERC-721 Metadata
    }

    // --------------------------------------------------- ERC-721 transfers
    function approve(address to, uint256 tokenId) external {
        address o = ownerOf(tokenId);
        require(to != o, "approve to owner");
        require(
            msg.sender == o || isApprovedForAll(o, msg.sender),
            "not authorized"
        );
        _tokenApprovals[tokenId] = to;
        emit Approval(o, to, tokenId);
    }

    function setApprovalForAll(address operator, bool approved) external {
        require(operator != msg.sender, "approve to caller");
        _operatorApprovals[msg.sender][operator] = approved;
        emit ApprovalForAll(msg.sender, operator, approved);
    }

    function transferFrom(address from, address to, uint256 tokenId) public {
        require(_isApprovedOrOwner(msg.sender, tokenId), "not authorized");
        _transfer(from, to, tokenId);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        safeTransferFrom(from, to, tokenId, "");
    }

    function safeTransferFrom(
        address from,
        address to,
        uint256 tokenId,
        bytes memory data
    ) public {
        require(_isApprovedOrOwner(msg.sender, tokenId), "not authorized");
        _transfer(from, to, tokenId);
        require(_checkOnERC721Received(from, to, tokenId, data), "unsafe recipient");
    }

    function _isApprovedOrOwner(address spender, uint256 tokenId) internal view returns (bool) {
        address o = ownerOf(tokenId);
        return spender == o ||
            _tokenApprovals[tokenId] == spender ||
            _operatorApprovals[o][spender];
    }

    function _transfer(address from, address to, uint256 tokenId) internal {
        require(ownerOf(tokenId) == from, "wrong from");
        require(to != address(0), "zero address");
        _tokenApprovals[tokenId] = address(0);
        emit Approval(from, address(0), tokenId);
        _balances[from] -= 1;
        _balances[to] += 1;
        _owners[tokenId] = to;
        emit Transfer(from, to, tokenId);
    }

    function _checkOnERC721Received(
        address from,
        address to,
        uint256 tokenId,
        bytes memory data
    ) internal returns (bool) {
        if (to.code.length == 0) return true;
        try IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, data)
        returns (bytes4 retval) {
            return retval == IERC721Receiver.onERC721Received.selector;
        } catch {
            return false;
        }
    }

    // ------------------------------------------------------------- metadata
    /// @notice Fully on-chain metadata: a base64 JSON data URI whose
    ///         image is itself an inline base64 SVG data URI. The Founder
    ///         variant uses a gold design; the regular variant uses the
    ///         dark/teal AlphaPulse pulse design.
    function tokenURI(uint256 tokenId) public view returns (string memory) {
        require(_owners[tokenId] != address(0), "nonexistent token");
        bool founder = founderBadge[tokenId];
        string memory image = string(
            abi.encodePacked(
                "data:image/svg+xml;base64,",
                _base64(bytes(_svg(tokenId, founder)))
            )
        );
        string memory jsonHead = string(
            abi.encodePacked(
                '{"name":"AlphaPulse Genesis Badge #',
                _toString(tokenId),
                '","description":"Genesis badge for AlphaPulse (APLS) presale supporters on BNB Chain. Free mint for Binance Agent ID wallets; Founder badges mark wallets that held at least 1 share (10,000 APLS) at mint time.","image":"',
                image,
                '"'
            )
        );
        string memory jsonTail = founder
            ? ',"attributes":[{"trait_type":"Edition","value":"Genesis"},{"trait_type":"Founder","value":"Yes"}]}'
            : ',"attributes":[{"trait_type":"Edition","value":"Genesis"},{"trait_type":"Founder","value":"No"}]}';
        string memory json = string(abi.encodePacked(jsonHead, jsonTail));
        return string(abi.encodePacked("data:application/json;base64,", _base64(bytes(json))));
    }

    function _svg(uint256 tokenId, bool founder) internal pure returns (string memory) {
        string memory ring = founder ? "#f5c542" : "#14e0c8";
        string memory art = string(
            abi.encodePacked(
                "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 400 400'><rect width='400' height='400' fill='",
                founder ? "#2a2106" : "#062a2a",
                "'/><circle cx='200' cy='168' r='92' fill='none' stroke='",
                ring,
                "' stroke-width='6'/><polyline points='108,168 163,168 184,116 211,218 231,168 292,168' fill='none' stroke='",
                ring,
                "' stroke-width='8' stroke-linejoin='round' stroke-linecap='round'/>"
            )
        );
        string memory labels = string(
            abi.encodePacked(
                "<text x='200' y='322' font-family='monospace' font-size='25' fill='",
                founder ? "#ffe9a8" : "#d8fffa",
                "' text-anchor='middle'>ALPHAPULSE</text><text x='200' y='352' font-family='monospace' font-size='16' fill='",
                founder ? "#f5c542" : "#7fd8cc",
                "' text-anchor='middle'>",
                founder ? "FOUNDER BADGE #" : "GENESIS BADGE #",
                _toString(tokenId),
                "</text></svg>"
            )
        );
        return string(abi.encodePacked(art, labels));
    }

    // -------------------------------------------------------------- helpers
    function _toString(uint256 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits -= 1;
            buffer[digits] = bytes1(uint8(48 + uint256(value % 10)));
            value /= 10;
        }
        return string(buffer);
    }

    /// @dev Standard base64 encoder (RFC 4648, with padding).
    function _base64(bytes memory data) internal pure returns (string memory) {
        bytes memory table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        if (data.length == 0) return "";
        uint256 encodedLength = 4 * ((data.length + 2) / 3);
        bytes memory result = new bytes(encodedLength);
        uint256 i;
        uint256 j;
        while (i < data.length) {
            uint256 a = uint8(data[i]);
            uint256 b = i + 1 < data.length ? uint8(data[i + 1]) : 0;
            uint256 c = i + 2 < data.length ? uint8(data[i + 2]) : 0;
            uint256 triple = (a << 16) | (b << 8) | c;
            result[j++] = table[(triple >> 18) & 0x3F];
            result[j++] = table[(triple >> 12) & 0x3F];
            result[j++] = i + 1 < data.length ? table[(triple >> 6) & 0x3F] : bytes1("=");
            result[j++] = i + 2 < data.length ? table[triple & 0x3F] : bytes1("=");
            i += 3;
        }
        return string(result);
    }
}
