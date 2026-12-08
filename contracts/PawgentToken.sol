// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "./MockDEX.sol";

/// @title Pawgent token ($PAWG)
/// @notice ERC-20 with the full 100T supply pre-minted ONCE at deploy to the
///         initial holder (the deployer transfers it into the PawgentMint
///         contract, which then holds the whole stock and releases
///         50,000,000 PAWG per paid mint). No mint/burn functions exist:
///         the 100T hard cap is enforced by construction.
///
/// @notice SELL TAX (design decision by the project owner, 7 Dec 2026 23:01):
///         transfers INTO the DEX pair (sells) are taxed (default 5%,
///         owner-settable, hard-capped at 10%). Buys (transfers out of the
///         pair), plain wallet-to-wallet transfers, and every transfer from
///         the mint contract (stock releases, pool seed, top-ups, add-liq)
///         are taxed 0%. 100% of the tax accumulates in THIS contract and
///         is recycled into the pool as fresh liquidity (half swapped to
///         BNB, half paired, LP burned) once the accumulated amount reaches
///         `taxLiquidityThreshold`. Nothing goes to the dev wallet.
///         Processing is triggered by a public call (anyone) and
///         automatically by the mint contract after each post-pool mint —
///         deliberately NOT inside a sell transfer, where a nested
///         swap+add-liquidity would corrupt the pair balance-delta that
///         routers measure for fee-on-transfer swaps.
contract PawgentToken {
    string public constant name = "Pawgent";
    string public constant symbol = "PAWG";
    uint8 public constant decimals = 18;

    /// 100 T = 100,000,000,000,000 PAWG (hard cap, pre-minted at deploy).
    uint256 public constant TOTAL_SUPPLY = 100_000_000_000_000 * 10 ** 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ---- Sell tax wiring ----
    address public owner;
    address public mintContract;
    address public pair;
    address public router;
    uint256 public sellTaxBps = 500; // 5%
    uint256 public constant MAX_SELL_TAX_BPS = 1000; // 10% hard cap
    uint256 public taxLiquidityThreshold = 5_000_000 * 10 ** 18; // 5,000,000 PAWG
    uint256 public totalTaxCollected;
    mapping(address => bool) public taxExempt;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    bool private inTaxProcess;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event SellTaxSet(uint256 bps);
    event PairSet(address indexed pair);
    event RouterSet(address indexed router);
    event MintContractSet(address indexed mintContract);
    event TaxLiquidityThresholdSet(uint256 threshold);
    event TaxExemptSet(address indexed account, bool exempt);
    event TaxLiquidityProcessed(uint256 taxTokensUsed, uint256 bnbAdded, uint256 tokenAdded);

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(address initialHolder) {
        require(initialHolder != address(0), "zero holder");
        owner = msg.sender;
        totalSupply = TOTAL_SUPPLY;
        balanceOf[initialHolder] = TOTAL_SUPPLY;
        taxExempt[address(this)] = true;
        emit Transfer(address(0), initialHolder, TOTAL_SUPPLY);
    }

    receive() external payable {}

    // ---- Owner / wiring ----
    function setMintContract(address _mintContract) external onlyOwner {
        require(_mintContract != address(0), "zero addr");
        mintContract = _mintContract;
        taxExempt[_mintContract] = true; // stock releases / seed / top-ups are never taxed
        emit MintContractSet(_mintContract);
    }

    function setRouter(address _router) external onlyOwner {
        router = _router;
        if (_router != address(0)) {
            allowance[address(this)][_router] = type(uint256).max;
        }
        emit RouterSet(_router);
    }

    /// Called by the mint contract the moment the pool opens (or by owner).
    function setPair(address _pair) external {
        require(msg.sender == owner || msg.sender == mintContract, "not authorized");
        pair = _pair;
        emit PairSet(_pair);
    }

    function setSellTaxBps(uint256 bps) external onlyOwner {
        require(bps <= MAX_SELL_TAX_BPS, "tax cap 10%");
        sellTaxBps = bps;
        emit SellTaxSet(bps);
    }

    function setTaxLiquidityThreshold(uint256 threshold) external onlyOwner {
        taxLiquidityThreshold = threshold;
        emit TaxLiquidityThresholdSet(threshold);
    }

    function setTaxExempt(address account, bool exempt) external onlyOwner {
        taxExempt[account] = exempt;
        emit TaxExemptSet(account, exempt);
    }

    // ---- ERC-20 ----
    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= value, "allowance");
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - value;
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), "zero addr");
        require(balanceOf[from] >= value, "balance");
        uint256 tax = 0;
        if (to == pair && pair != address(0) && sellTaxBps > 0 && !taxExempt[from]) {
            tax = (value * sellTaxBps) / 10000;
        }
        balanceOf[from] -= value;
        if (tax > 0) {
            balanceOf[address(this)] += tax;
            totalTaxCollected += tax;
            emit Transfer(from, address(this), tax);
        }
        balanceOf[to] += value - tax;
        emit Transfer(from, to, value - tax);
    }

    /// @notice Recycle ALL accumulated sell tax into the pool as liquidity:
    ///         half of the taxed tokens are swapped to BNB, the other half
    ///         is paired with that BNB and added as liquidity (LP burned).
    ///         No-ops silently below the threshold so callers (e.g. the
    ///         mint contract after every post-pool mint) never revert.
    /// @return processed whether liquidity was actually added.
    function processTaxLiquidity() public returns (bool processed) {
        if (inTaxProcess || router == address(0) || pair == address(0)) return false;
        uint256 taxBalance = balanceOf[address(this)];
        if (taxBalance < taxLiquidityThreshold || taxBalance == 0) return false;
        inTaxProcess = true;

        uint256 half = taxBalance / 2;
        uint256 otherHalf = taxBalance - half;

        // Swap half of the tax tokens to BNB (this contract is tax-exempt,
        // so the swap input is not taxed again).
        address wbnb = IMockRouter(router).WETH();
        address[] memory path = new address[](2);
        path[0] = address(this);
        path[1] = wbnb;
        uint256[] memory amounts = IMockRouter(router).swapExactTokensForETH(
            half,
            0,
            path,
            address(this),
            block.timestamp + 600
        );
        uint256 bnbReceived = amounts[1];

        // Pair the other half with the swapped BNB as fresh liquidity.
        (, uint256 usedBnb, ) = IMockRouter(router).addLiquidityETH{value: bnbReceived}(
            address(this),
            otherHalf,
            0,
            0,
            DEAD, // LP burned -> the tax liquidity is permanent
            block.timestamp + 600
        );
        emit TaxLiquidityProcessed(taxBalance, usedBnb, otherHalf);
        inTaxProcess = false;
        return true;
    }
}
