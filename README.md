# AgentPurse

**An AI agent wallet where the owner sets the rules - and the chain enforces them.**

ChainShift 2026, Round 1, Problem Statement PS-02 (AI agents with onchain wallets), by team DSW Enterprises.

> "AI agents can plan and act, but they can't pay for things safely. Build an agent that holds its own testnet wallet and pays for APIs, data or services per request, within limits set by its owner."

## Deployed (Base Sepolia testnet)

- Contract: [`0x74575ba58d33158622F520194EFCCaa1F1c655df`](https://sepolia.basescan.org/address/0x74575ba58d33158622F520194EFCCaa1F1c655df)
- Deployment tx: [`0x67998d3376d67583793e25dc8dd2bd7ffc498b346f7404b6d7f4c58b927e7a6a`](https://sepolia.basescan.org/tx/0x67998d3376d67583793e25dc8dd2bd7ffc498b346f7404b6d7f4c58b927e7a6a)
- Testnet only - free faucet funds, no real money, no token sale.

## How it works

One vault contract per agent. The owner funds it; the agent key signs EIP-712 intents
(amount, payee, server-issued `requestHash`, `maxGasFee`, bitmap nonce, expiry); the
contract decides by the numbers: it pays, queues the intent as PENDING, or reverts.

- **Soft auto-approve cap** for small payments; **hard caps** per payment, per day and per vendor.
- **Velocity guard**: max 5 settlements per rolling hour as a fixed 5-slot `uint40` ring buffer (O(1) check; pending intents count too).
- **Payee allowlist** (toggleable) and per-vendor budgets.
- **Replay protection**: each `requestHash` is usable once; Permit2-style bitmap nonces keep parallel requests independent.
- **PENDING queue** (capped at 10): over-soft-cap intents wait onchain; the owner approves or rejects, paying gas on `approvePending()` for the MVP.
- **Permissionless relay**: anyone can relay a signed intent; the relayer is reimbursed only on settlement, bounded by `maxGasFee`.
- **Blast radius**: the hot agent key signs intents only; worst case is the soft cap times the velocity guard. The owner key stays offline, rotates the agent key in one transaction, and can freeze the vault in one transaction.

## Onchain smoke test (passed)

Executed against the deployed contract on Base Sepolia:

1. Under-soft-cap intent signed by the agent key -> `PaymentExecuted`, payee received funds.
2. Over-soft-cap intent -> `PaymentPending`, queued onchain.
3. `rejectPending()` -> `PendingRejected` (queue cleared).
4. `approvePending()` -> settlement paid to the payee.

## Layout

- `contracts/AgentPurse.sol` - the vault (Solidity 0.8.26, no external dependencies).
- `scripts/deploy.js` - deployment and smoke-test script (ethers v6).

## Roadmap (Round 2 build)

Adversarial unit tests, ERC-20 stablecoin support, relayer marketplace, dashboard.
