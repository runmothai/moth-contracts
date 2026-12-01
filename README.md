# Moth contracts

The smart contracts behind [Moth](https://runmoth.ai) on Robinhood Chain (chain id 4663). They take payments for credit, split the $MOTH swap tax, move funds between USDG, ETH and $MOTH, and pay out withdrawals in USDG.

Each live contract's file here is its exact source. The table below lists them, and [Check the live code](#check-the-live-code) shows how to confirm it yourself.

## Live contracts

| Contract | Address | Source |
|---|---|---|
| Tax splitter | `0x86234b07F0f08d7Ab364BA141ca59bcf3938365C` | `vault-and-splitter/src/MothTaxSplitter.sol` |
| Vault | `0xC35254c7Fd114a553E8f83336e569F7a11B4D39a` | not published here |
| ETH to USDG route | `0x095f4E391912153B73FeF7956F0eAb353b0612C8` | `vault-and-splitter/src/swappers/UsdgSwapper.sol` |
| USDG to ETH route | `0x7aef33F3d0d9c6F07e1e845f63454aea4BE3799e` | `vault-and-splitter/src/swappers/UsdgSeller.sol` |
| $MOTH to ETH route | `0x0f751404A519513e1b9183fF6A7f59f51356132B` | `vault-and-splitter/src/swappers/PonsTokenSeller.sol` |
| ETH to $MOTH route | `0x522F4434fD7D6F7ccEEbdC528Ec4fCDa6151B6e5` | `vault-and-splitter/src/swappers/PonsTokenBuyer.sol` |
| Deposit factory | `0xb37AcC1E91E3b94b77c2284151069D680DDa083f` | `deposits/src/DepositFactory.sol` |
| Deposit forwarder (implementation) | `0x950a24b4911e5D46b4d3eA30E09100Eb75991aE1` | `deposits/src/DepositForwarder.sol` |
| Withdrawals (MothHolderClaims) | `0x0ED89A8FB9558f0f9b93D0dB5Dfd68F5d82a22A0` | `vault-and-splitter/src/MothHolderClaims.sol` |

The $MOTH token is `0xB15Cd4C4E42Cdb25fc939815711EA7875F4AA844`. It was created on Pons, so its code is Pons's and is not in this repository. This repository is not an offer of $MOTH or any other token.

## What each part does

**Deposits.** Each Moth account has its own deposit address on Robinhood Chain. It is a minimal forwarder (an ERC-1167 clone) whose address the API works out before anything is deployed. Anyone can call `sweep` on the factory to deploy missing forwarders and send what they hold to the vault, because funds can only go to the vault. The forwarder has no owner and no upgrade path.

**Vault.** The vault holds what people pay for credit. Credit itself lives in Moth's ledger, not in the contract.

**Tax splitter.** Pons charges a creator tax on every $MOTH buy and sell and pays it to the splitter in ETH. One keeper call, `distribute`, collects it and splits it three ways by shares the owner sets.

| Share | Today (basis points) | Goes to |
|---|---|---|
| Burn | 1,667 | $MOTH bought on Pons and sent to `0x000000000000000000000000000000000000dEaD` |
| Holder credit | 3,333 | swapped to USDG and paid to the vault, where it becomes credit for holders |
| Development | 5,000 | ETH to the development wallet |

The split changed on 2026-12-01 (The Moth Shift), from 833 / 2,500 / 6,667, with one `setSplit` call in block 127,391,457 (tx `0x27a2a453847b4ea167dae1a84c71b4ce3cc803328d9cd0825410ca3ace89c4f3`). The 3% tax did not change.

Every change to the split, the wallets, the routes or the keeper emits an event. There is no upgrade path, and ETH and $MOTH leave the splitter only through `distribute`.

**Swap routes.** Each route takes its input, measures what reaches the recipient, checks it against the caller's minimum and returns unused input. The two $MOTH routes trade on Pons against native ETH, using the bonding curve before graduation and the Uniswap v4 pool after it. The two USDG routes trade in the native ETH and USDG Uniswap v4 pool (fee 500, tick spacing 10, no hook).

**Withdrawals.** People who withdraw their Moth balance as USDG claim it themselves from MothHolderClaims, with one signature from their own wallet. Nobody else can move it.

- The owner's daily batch moves the USDG for new withdrawals from the vault to the contract and posts a Merkle root. Each leaf is a wallet and everything that wallet has been granted so far, so a later root keeps every earlier amount.
- `claim(cumulative, proof)` pays the caller what their leaf grants beyond what they were already paid. Only the wallet in the leaf can claim it, and the USDG goes to that wallet.
- `setRoot` refuses a total that goes down or that exceeds the USDG held plus the USDG already claimed, so the contract never promises more than it holds. A claim never pays past the root's total.
- The owner can sweep only the USDG above what the current root still owes, and can pause claims. Ownership moves in two steps. There is no upgrade path.

The tree uses the leaf `keccak256(bytes.concat(keccak256(abi.encode(wallet, cumulative))))` (OpenZeppelin's standard leaf) and the node `keccak256(abi.encodePacked(min(a, b), max(a, b)))`. Leaves are sorted by hash, each level is paired left to right, and an odd last node is carried up unchanged. `vault-and-splitter/test/fixtures/holder-claims-vector.json` is a worked example with every leaf, proof and root, built by `vault-and-splitter/script/merkle-vector.mjs`.

## Build and test

You need [Foundry](https://getfoundry.sh) and solc 0.8.35. The tests use no libraries, so nothing else is downloaded.

```bash
cd vault-and-splitter
forge build
forge test --no-match-path 'test/fork/*'
```

```bash
cd deposits
forge test
```

The fork tests in `vault-and-splitter/test/fork/` run against the real Pons, Uniswap and USDG contracts, and the live vault, on a fork of Robinhood Chain.

```bash
cd vault-and-splitter
RPC=https://rpc.mainnet.chain.robinhood.com
FORK_URL=$RPC forge test --match-path 'test/fork/*' --fork-url $RPC --fork-block-number $(( $(cast block-number --rpc-url $RPC) - 100 ))
```

Rebuilding the withdrawals test vector and checking it against the file needs Node and viem.

```bash
cd vault-and-splitter
npm install viem
node script/merkle-vector.mjs --check
```

## Check the live code

Solidity puts a hash of a contract's sources and settings at the end of its bytecode. If the hash in your build equals the one on chain, the sources match exactly, comments included. This checks the tax splitter.

```bash
cd vault-and-splitter
forge build
cast code 0x86234b07F0f08d7Ab364BA141ca59bcf3938365C --rpc-url https://rpc.mainnet.chain.robinhood.com | tail -c 120
jq -r .deployedBytecode.object out/MothTaxSplitter.sol/MothTaxSplitter.json | tail -c 120
```

The two lines should end the same. Use the same steps for any contract in the table with a source.

## Audit

These contracts have not had an independent audit. They are tested with unit tests and with fork tests against the live chain. Read the code before you rely on it.

## Security

Found a problem? Email dev@runmoth.ai. Please don't open a public issue for a security bug.

## License

MIT. See [LICENSE](LICENSE).
