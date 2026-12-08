# Pawgent ($PAWG)

Pawgent is an Agent ID-gated token on BNB Chain (BSC, chainId 56). Holding a
Binance Agent ID is the key: only wallets that hold one can mint.

- **Website:** https://pawgent.pages.dev
- **X:** [@pawagent_](https://x.com/pawagent_)

## Contracts (BSC mainnet, verified on Sourcify)

| Contract | Address |
|---|---|
| PawgentToken ($PAWG) | `0xcC95a4CfDC91a159bB381753eF0605DC521016e8` |
| PawgentMint | `0xF30B5c32D4E85b65Cf809CB0D34ad83CB47ABDda` |

- Max supply: 100,000,000,000,000 PAWG (100T), minted once to the mint contract.
- The mint contract gates every mint on the Agent ID registry
  (`0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F`): the caller must hold an
  Agent ID (`balanceOf > 0`).

## How minting works

**Free mint** — `freeMint()`

- Up to 5 free mints per Agent ID, 50,000,000 PAWG per mint.
- Attach exactly **100000000000000 wei (0.0001 BNB)** as `msg.value`. This is
  an **entry gate**, not a price: the mint itself is free, and the gate value
  is the anti-bot entry check required by the contract. Any other value
  reverts.

**Paid mint** — `mint(address referrer)`

- 50,000,000 PAWG per mint for exactly 0.002 BNB.
- Base quota is 10 paid mints per Agent ID, plus 1 extra quota for each bound
  referral. A referrer is bound permanently on your first paid mint.
- At the 10,000th paid mint the contract automatically seeds the PancakeSwap
  pool (16 BNB + 400,000,000 PAWG) and burns the LP tokens. After the pool is
  open, paid mints follow the market price with a top-up to the full
  50,000,000 PAWG package.

**Refund safety net** — if the pool has not opened within 24 hours of the
mint start, the owner can activate the refund window; paid minters then claim
a 100% refund of the BNB held by the contract for their mints during a 3-day
claim window (free mints are not refundable — they cost nothing but the entry
gate).

## Repository contents

- `contracts/PawgentToken.sol` — the $PAWG ERC-20 token.
- `contracts/PawgentMint.sol` — the gated mint / pool-seeding / refund contract.
- `artifacts/` — ABIs of both deployed contracts.

## License

MIT — see [LICENSE](LICENSE).
