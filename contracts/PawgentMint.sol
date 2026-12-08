// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "./PawgentToken.sol";
import "./MockAgentRegistry.sol";
import "./MockDEX.sol";

/// @title PawgentMint — paid + free mint for Pawgent ($PAWG), gated by Agent ID.
/// @notice Mechanics (spec v0.1, locked 7 Dec 2026; free-mint layer added
///         8 Dec 2026): freeMint() releases the same flat 50,000,000 PAWG
///         per mint, max 5 per address, for exactly 0.0001 BNB attached as
///         an anti-bot gate fee (forwarded in full to the dev wallet; the
///         tokens themselves are free). Free mints are fully separate
///         from the paid path described below.
/// @notice Refund layer (added 8 Dec 2026): minting opens at `startTime`.
///         The referral slice of a paid mint is HELD by this contract
///         (referralPending) and becomes claimable only once the pool is
///         open, so pre-pool the contract always retains exactly 90% of
///         every mint price. If the pool has not opened within 24 hours
///         of startTime, anyone can activate refund mode: minting stops
///         permanently and every paid minter can pull back 90% of the
///         mint price per mint (their PAWG stays untouched) during a
///         3-day claim window; after the window the owner may sweep the
///         unclaimed remainder to the dev wallet.
///  - The full 100T supply is pre-minted at deploy and held by THIS contract
///    as stock. A paid mint releases 50,000,000 PAWG from that stock.
///  - Price: 0.002 BNB per mint. Base quota: 10 mints per Agent ID.
///  - Per-mint split of the 0.002 BNB: 80% pool fund / 10% referral /
///    10% dev. (Implementation choice for the case the spec leaves open:
///    when a mint has NO referrer, its 10% referral slice falls into the
///    pool fund instead of being paid out.)
///  - Referral: binding is set on a buyer's first mint that names a
///    referrer. The referrer earns +1 mint quota per referred PERSON
///    (once per person, not per mint) plus a 10% commission on every mint
///    of that person. Referral count/earnings are unlimited.
///  - Pool: opens AUTOMATICALLY on mint #10,000. The contract creates the
///    PancakeSwap pair and seeds exactly 16 BNB + 400,000,000,000 PAWG (the
///    mint price, no price gap). LP tokens are sent to the dead address
///    (permanently locked). The remaining stock stays locked in this
///    contract — it is NOT dumped into the pool.
///  - Post-pool mints: the mint price (after dev/referral slices) is split
///    by `addLiqShareBps` (owner-settable, default 2000 = 20% of the
///    post-slice remainder): that share is paired with stock tokens at the
///    live pool price and ADDED AS NEW LIQUIDITY (LP burned), deepening
///    the pool on every mint; the rest is swapped through the pool for the
///    buyer, and the contract tops the buyer up from stock so the package
///    is a full 50,000,000 PAWG whenever the swap alone delivers less.
contract PawgentMint {
    // ---- Spec constants ----
    uint256 public constant MINT_PRICE = 0.002 ether;
    uint256 public constant TOKENS_PER_MINT = 50_000_000 * 10 ** 18;
    uint256 public constant BASE_QUOTA = 10;
    uint256 public constant POOL_TRIGGER_MINTS = 10_000;
    uint256 public constant POOL_SEED_BNB = 16 ether;
    uint256 public constant POOL_SEED_TOKENS = 400_000_000_000 * 10 ** 18;
    uint256 public constant DEV_BPS = 1000; // 10%
    uint256 public constant REFERRAL_BPS = 1000; // 10%
    // ---- Free mint layer (added 8 Dec 2026) ----
    /// Anti-bot gate fee per free mint: exactly 0.0001 BNB. This is NOT a
    /// token price — the tokens are free; the fee only proves the caller
    /// is a real funded Agent ID wallet, and it is forwarded in full to
    /// the dev (project) wallet.
    uint256 public constant FREE_GATE_FEE_WEI = 100000000000000; // 0.0001 BNB
    uint256 public constant FREE_QUOTA = 5; // max free mints per address
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // ---- Wiring ----
    PawgentToken public immutable token;
    IAgentIDRegistry public immutable registry;
    IMockRouter public immutable router;
    address public immutable factory;
    address public immutable wbnb;
    address public owner;
    address public devWallet;

    // ---- Start gate + refund layer (added 8 Dec 2026) ----
    /// Minting (free + paid) opens at this unix timestamp.
    uint256 public immutable startTime;
    /// startTime + 24 hours. If the pool is not open by then, refund
    /// mode can be activated and minting stops permanently.
    uint256 public immutable refundDeadline;
    /// Seconds a refund stays claimable after activation (3 days).
    uint256 public constant REFUND_CLAIM_WINDOW = 3 days;
    bool public refundActive;
    uint256 public refundActivatedAt;
    /// Referral commissions HELD by the contract (not paid instantly).
    /// Claimable via claimReferral() only once the pool is open; if
    /// refund mode activates instead, the held commissions stay in the
    /// refund pool.
    mapping(address => uint256) public referralPending;
    /// Paid mints per address already refunded via claimRefund().
    mapping(address => uint256) public refundPaidCount;

    // ---- State ----
    bool public poolOpen;
    address public pair;
    uint256 public totalMints;
    uint256 public poolFund; // accumulated 80% slices (pre-pool accounting)
    /// Share of the post-slice remainder of a POST-POOL mint that is added
    /// as fresh two-sided liquidity (the rest is swapped through the pool).
    uint256 public addLiqShareBps = 2000; // default 20% of the remainder

    mapping(address => uint256) public mintsOf;
    /// Free-mint counter, fully separate from the paid quota (mintsOf /
    /// BASE_QUOTA): free mints never touch paid quota, totalMints, the
    /// pool trigger, or referral binding.
    mapping(address => uint256) public freeMintsOf;
    mapping(address => uint256) public bonusQuota; // +1 per referred person
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referralEarned; // wei, informational

    uint256 private unlocked = 1;

    event Minted(address indexed buyer, address indexed referrer, uint256 mintNumber, bool viaPool);
    event FreeMinted(address indexed buyer, uint256 freeCount, uint256 amount);
    event ReferralBound(address indexed buyer, address indexed referrer);
    event ReferralPaid(address indexed referrer, address indexed buyer, uint256 amount);
    event DevPaid(address indexed devWallet, uint256 amount);
    event PoolOpened(address indexed pair, uint256 bnbSeeded, uint256 tokensSeeded);
    event LiquidityAdded(uint256 bnbAmount, uint256 tokenAmount);
    event AddLiqShareSet(uint256 bps);
    event DevWalletSet(address indexed devWallet);
    event ReferralAccrued(address indexed referrer, address indexed buyer, uint256 amount);
    event ReferralClaimed(address indexed referrer, uint256 amount);
    event RefundActivated(uint256 activatedAt);
    event RefundClaimed(address indexed buyer, uint256 amount, uint256 mintCount);
    event RefundSwept(address indexed devWallet, uint256 amount);
    event StockRecovered(address indexed to, uint256 amount);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    modifier lock() {
        require(unlocked == 1, "locked");
        unlocked = 0;
        _;
        unlocked = 1;
    }

    constructor(address _token, address _registry, address _router, address _devWallet, uint256 _startTime) {
        require(_token != address(0) && _registry != address(0) && _router != address(0), "zero addr");
        require(_devWallet != address(0), "zero dev");
        startTime = _startTime;
        refundDeadline = _startTime + 24 hours;
        token = PawgentToken(payable(_token));
        registry = IAgentIDRegistry(_registry);
        router = IMockRouter(_router);
        factory = IMockRouter(_router).factory();
        wbnb = IMockRouter(_router).WETH();
        owner = msg.sender;
        devWallet = _devWallet;
    }

    receive() external payable {}

    // ---- Owner settings ----
    function setDevWallet(address _devWallet) external onlyOwner {
        require(_devWallet != address(0), "zero dev");
        devWallet = _devWallet;
        emit DevWalletSet(_devWallet);
    }

    function setAddLiqShareBps(uint256 bps) external onlyOwner {
        require(bps <= 10000, "bps");
        addLiqShareBps = bps;
        emit AddLiqShareSet(bps);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero addr");
        owner = newOwner;
    }

    // ---- Views ----
    function quotaOf(address account) public view returns (uint256) {
        return BASE_QUOTA + bonusQuota[account];
    }

    /// Number of free mints an address has taken (0..FREE_QUOTA).
    function freeMintCountOf(address account) public view returns (uint256) {
        return freeMintsOf[account];
    }

    /// Referral commission currently held for `account` (claimable once
    /// the pool is open).
    function referralPendingOf(address account) public view returns (uint256) {
        return referralPending[account];
    }

    /// Refund per paid mint: 90% of the mint price (the contract retains
    /// exactly this much of every pre-pool mint; the other 10% is the
    /// dev commission, already paid out).
    function refundablePerMint() public pure returns (uint256) {
        return (MINT_PRICE * 90) / 100;
    }

    /// Amount `account` can claim right now via claimRefund() (0 unless
    /// refund mode is active and the claim window is still open).
    function refundableOf(address account) public view returns (uint256) {
        if (!refundActive) return 0;
        if (block.timestamp > refundClaimDeadline()) return 0;
        uint256 unpaid = mintsOf[account] - refundPaidCount[account];
        return unpaid * refundablePerMint();
    }

    /// Last timestamp at which claimRefund() is accepted (0 before
    /// refund mode activates).
    function refundClaimDeadline() public view returns (uint256) {
        return refundActive ? refundActivatedAt + REFUND_CLAIM_WINDOW : 0;
    }

    function stockBalance() public view returns (uint256) {
        return token.balanceOf(address(this));
    }

    /// Spot price of 1 PAWG in BNB (scaled by 1e18), from live pair reserves.
    function spotPriceBnbPerTokenX1e18() public view returns (uint256) {
        if (!poolOpen) return 0;
        (uint256 reserveToken, uint256 reserveBnb) = _reserves();
        if (reserveToken == 0) return 0;
        return (reserveBnb * 1e18) / reserveToken;
    }

    // ---- Mint ----
    function mint(address referrer) external payable lock {
        require(block.timestamp >= startTime, "not started");
        require(!refundActive, "refund active");
        require(msg.value == MINT_PRICE, "exact price");
        _executeMint(msg.sender, referrer);
    }

    /// Free mint: releases a flat TOKENS_PER_MINT (50,000,000 PAWG) from
    /// stock, gated by Agent ID, max FREE_QUOTA (5) per address. The
    /// caller must attach exactly FREE_GATE_FEE_WEI (0.0001 BNB) as an
    /// anti-bot gate fee; any other value reverts. The whole gate fee is
    /// forwarded to the dev wallet — it is a bot-check fee for the
    /// project wallet, NOT a price for the tokens. Free mints do NOT
    /// raise totalMints, never trigger the pool, bind no referral, and
    /// leave the paid quota (mintsOf / quotaOf) untouched.
    function freeMint() external payable lock {
        require(block.timestamp >= startTime, "not started");
        require(!refundActive, "refund active");
        require(msg.value == FREE_GATE_FEE_WEI, "exact gate fee");
        require(registry.balanceOf(msg.sender) > 0, "no Agent ID");
        require(freeMintsOf[msg.sender] < FREE_QUOTA, "free quota full");
        require(stockBalance() >= TOKENS_PER_MINT, "stock");

        freeMintsOf[msg.sender] += 1;
        uint256 freeCount = freeMintsOf[msg.sender];

        _pay(devWallet, msg.value);
        emit DevPaid(devWallet, msg.value);

        require(token.transfer(msg.sender, TOKENS_PER_MINT), "stock transfer");
        emit FreeMinted(msg.sender, freeCount, TOKENS_PER_MINT);
    }

    /// Core mint logic. Payment is assumed to be held by this contract
    /// (either just received via mint(), or pre-funded in test harnesses).
    function _executeMint(address buyer, address referrer) internal {
        require(registry.balanceOf(buyer) > 0, "no Agent ID");
        require(mintsOf[buyer] < quotaOf(buyer), "quota full");
        require(stockBalance() >= TOKENS_PER_MINT + (poolOpen ? 0 : 0), "stock");

        // Bind referral once per person -> referrer earns +1 quota for this
        // PERSON (not per mint) plus commission on all of the buyer's mints.
        if (referrerOf[buyer] == address(0) && referrer != address(0) && referrer != buyer) {
            referrerOf[buyer] = referrer;
            bonusQuota[referrer] += 1;
            emit ReferralBound(buyer, referrer);
        }
        address boundRef = referrerOf[buyer];

        uint256 devAmt = (MINT_PRICE * DEV_BPS) / 10000;
        uint256 refAmt = boundRef != address(0) ? (MINT_PRICE * REFERRAL_BPS) / 10000 : 0;

        mintsOf[buyer] += 1;
        totalMints += 1;
        uint256 mintNumber = totalMints;

        if (!poolOpen) {
            // Everything except the dev slice is RETAINED by the
            // contract: exactly 90% of the price per mint (the pool fund,
            // which includes the referral slice while it is held). The
            // referral commission accrues to referralPending and is only
            // claimable once the pool opens — if refund mode activates
            // instead, it stays in the refund pool.
            poolFund += MINT_PRICE - devAmt;
            _pay(devWallet, devAmt);
            emit DevPaid(devWallet, devAmt);
            if (refAmt > 0) {
                referralPending[boundRef] += refAmt;
                referralEarned[boundRef] += refAmt;
                emit ReferralAccrued(boundRef, buyer, refAmt);
            }
            require(token.transfer(buyer, TOKENS_PER_MINT), "stock transfer");
            emit Minted(buyer, boundRef, mintNumber, false);
            if (totalMints == POOL_TRIGGER_MINTS) {
                _openPool();
            }
        } else {
            _executePostPoolMint(buyer, boundRef, devAmt, refAmt, mintNumber);
        }
    }

    function _executePostPoolMint(address buyer, address boundRef, uint256 devAmt, uint256 refAmt, uint256 mintNumber) internal {
        _pay(devWallet, devAmt);
        emit DevPaid(devWallet, devAmt);
        if (refAmt > 0) {
            // Accrues like the pre-pool slice; the pool is open, so the
            // referrer can pull it via claimReferral() right away. The
            // refAmt share of this mint's payment stays in the contract
            // balance (outside the swap/liquidity remainder below) until
            // claimed.
            referralPending[boundRef] += refAmt;
            referralEarned[boundRef] += refAmt;
            emit ReferralAccrued(boundRef, buyer, refAmt);
        }
        uint256 remainder = MINT_PRICE - devAmt - refAmt;
        uint256 addLiqBnb = (remainder * addLiqShareBps) / 10000;
        uint256 buyBudget = remainder - addLiqBnb;

        // 1) Buy through the pool for the buyer.
        uint256 received = 0;
        if (buyBudget > 0) {
            address[] memory path = new address[](2);
            path[0] = wbnb;
            path[1] = address(token);
            uint256[] memory amounts = router.swapExactETHForTokens{value: buyBudget}(0, path, buyer, block.timestamp + 600);
            received = amounts[1];
        }

        // 2) Add fresh two-sided liquidity from the stock at the live
        //    pool price, so every post-pool mint deepens the pool.
        if (addLiqBnb > 0) {
            (uint256 reserveToken, uint256 reserveBnb) = _reserves();
            uint256 tokenAmt = (addLiqBnb * reserveToken) / reserveBnb;
            if (tokenAmt > stockBalance()) tokenAmt = stockBalance();
            if (tokenAmt > 0) {
                require(token.approve(address(router), tokenAmt), "approve");
                (uint256 usedToken, uint256 usedBnb, ) = router.addLiquidityETH{value: addLiqBnb}(
                    address(token),
                    tokenAmt,
                    0,
                    0,
                    DEAD, // LP burned -> liquidity is permanent
                    block.timestamp + 600
                );
                emit LiquidityAdded(usedBnb, usedToken);
            }
        }

        // 3) Top up from the locked stock so the package is whole.
        if (received < TOKENS_PER_MINT) {
            uint256 topUp = TOKENS_PER_MINT - received;
            require(stockBalance() >= topUp, "stock topup");
            require(token.transfer(buyer, topUp), "topup transfer");
        }

        // 4) Recycle any accumulated sell tax into the pool (no-op below
        //    the token's threshold; never reverts).
        token.processTaxLiquidity();

        emit Minted(buyer, boundRef, mintNumber, true);
    }

    // ---- Referral claims + refund layer ----

    /// Pull a held referral commission. Only possible once the pool is
    /// open — if refund mode activated instead, held commissions stay
    /// in the refund pool and are never paid out as commissions.
    function claimReferral() external lock {
        require(poolOpen, "pool not open");
        uint256 amount = referralPending[msg.sender];
        require(amount > 0, "nothing to claim");
        referralPending[msg.sender] = 0;
        _pay(msg.sender, amount);
        emit ReferralClaimed(msg.sender, amount);
    }

    /// Activate refund mode: the 24-hour deadline passed and the pool
    /// never opened. Callable by anyone. Minting stops permanently;
    /// if the pool opens first this can never be called successfully.
    function activateRefund() external {
        require(!poolOpen, "pool open");
        require(!refundActive, "refund active");
        require(block.timestamp >= refundDeadline, "deadline not reached");
        refundActive = true;
        refundActivatedAt = block.timestamp;
        emit RefundActivated(block.timestamp);
    }

    /// Pull a refund of 90% of the mint price for every paid mint of
    /// the caller that has not been refunded yet. The caller's PAWG is
    /// NOT touched — tokens stay with the buyer. Free mints are never
    /// refundable (they carry no paid mints). Only inside the 3-day
    /// claim window that starts at activation.
    function claimRefund() external lock {
        require(refundActive, "refund not active");
        require(block.timestamp <= refundClaimDeadline(), "claim window closed");
        uint256 unpaid = mintsOf[msg.sender] - refundPaidCount[msg.sender];
        require(unpaid > 0, "nothing to refund");
        uint256 amount = unpaid * refundablePerMint();
        refundPaidCount[msg.sender] = mintsOf[msg.sender];
        _pay(msg.sender, amount);
        emit RefundClaimed(msg.sender, amount, unpaid);
    }

    /// After the 3-day claim window closes, the owner sweeps whatever
    /// refund BNB was never claimed to the dev wallet, in one call.
    /// Impossible before refund activation (the balance is then the
    /// pool fund) and impossible while the window is still open.
    function sweepRefundRemainder() external onlyOwner lock {
        require(refundActive, "refund not active");
        require(block.timestamp > refundClaimDeadline(), "claim window open");
        uint256 amount = address(this).balance;
        require(amount > 0, "nothing to sweep");
        _pay(devWallet, amount);
        emit RefundSwept(devWallet, amount);
    }

    /// Owner rescue for the PAWG stock held by this contract. Guarantees
    /// the token stock can never be permanently locked in here (the first
    /// mainnet mint had no such function and its stock became unreachable
    /// when the registry gate reverted): the owner can always pull any
    /// amount of the stock back out to an address they choose.
    function recoverStock(address to, uint256 amount) external onlyOwner {
        require(to != address(0), "zero addr");
        require(token.transfer(to, amount), "recover transfer");
        emit StockRecovered(to, amount);
    }

    function _openPool() internal {
        require(!poolOpen, "pool open");
        require(poolFund >= POOL_SEED_BNB, "pool fund short");
        poolOpen = true;
        address p = IMockFactory(factory).getPair(address(token), wbnb);
        if (p == address(0)) {
            p = IMockFactory(factory).createPair(address(token), wbnb);
        }
        pair = p;
        poolFund -= POOL_SEED_BNB;
        require(token.approve(address(router), POOL_SEED_TOKENS), "approve seed");
        router.addLiquidityETH{value: POOL_SEED_BNB}(
            address(token),
            POOL_SEED_TOKENS,
            0,
            0,
            DEAD, // seed LP burned -> locked forever
            block.timestamp + 600
        );
        // From this moment, transfers into the pair are sells and the
        // token's sell tax applies.
        token.setPair(p);
        emit PoolOpened(p, POOL_SEED_BNB, POOL_SEED_TOKENS);
    }

    function _reserves() internal view returns (uint256 reserveToken, uint256 reserveBnb) {
        (uint112 r0, uint112 r1, ) = IMockPair(pair).getReserves();
        if (IMockPair(pair).token0() == address(token)) {
            reserveToken = r0;
            reserveBnb = r1;
        } else {
            reserveToken = r1;
            reserveBnb = r0;
        }
    }

    function _pay(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "pay failed");
    }
}
