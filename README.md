# TimeLockMerkleDropH10 — Secret Santa (#simsanta) Hour 10 for cee.wtf

**Hour 10 — Strict Time-Lock: Zero Claims Before unlockAt, Zero After +24h.**

A contracts-only Sepolia (chain id 11155111) launch of one standalone contract,
`TimeLockMerkleDropH10` (`src/TimeLockMerkleDropH10.sol`). It is a non-token, time-locked Merkle
claim vault. It cannot be paused or upgraded, and it has no proxy, no minting, no protocol token and
no fees.

## Deployment parameters (all baked in, zero constructor arguments)

| Name | Value |
|---|---|
| `symbol()` | `"TLMD10"` |
| `totalSupply()` | `0` |
| `DROP_HOUR` | `10` |
| `UNLOCK_AT` | `1798686000` (2026-12-31T03:00:00Z), inclusive |
| `EXPIRES_AT` | `1798772400` (2027-01-01T03:00:00Z), exclusive. Exactly 86 400 s after unlock |
| `MERKLE_ROOT` | `0xf4ebe276429b348f4b2eb4e5d3b7d809c5155843057b693f377181bce875988e` |
| `owner()` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3`, the launch owner, as a constant |

The constructor never reads `block.timestamp` and cannot revert. A fuzz test deploys it at
arbitrary timestamps to check this. Deployment sends 0 ETH. The constructor is not payable and calls
no other contract. The launch manifest entry is `TimeLockMerkleDropH10` with `constructorArgs: []`.

Compiler: `foundry.toml` pins solc 0.8.26, the version this network carries offline. The source
declares `pragma solidity ^0.8.24`, so it is 0.8.24-compatible and is built with 0.8.26.
`bytecode_hash = "none"`, optimizer at 200 runs. OpenZeppelin Contracts v5.1.0 and forge-std v1.9.7
are vendored under `lib/`. The only library used, `MerkleProof.verify`, is internal, so the bytecode
needs no linking.

## Behaviour

- `isWindowOpen()` returns `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`.
- `claim(index, leaf, proof)` checks these in order:
  1. `NotYetUnlocked` if `now < UNLOCK_AT`.
  2. `DropExpired` if `now >= EXPIRES_AT`.
  3. `AlreadyClaimed` if the bit for `index` is already set.
  4. `InvalidProof` if `leaf != leafFor(index, msg.sender)`, i.e.
     `keccak256(bytes.concat(keccak256(abi.encode(index, msg.sender))))`.
  5. `InvalidProof` if `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` fails.

  It then sets the bit in a packed bitmap (`index / 256` is the word, `index % 256` the bit), stores
  `(msg.sender, leaf, uint64(now))` and emits
  `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
- `isClaimed(index)`, `claimRecord(index)` → `(claimant, leaf, claimedAt)`, and
  `verifyLeaf(leaf, proof)` are views. `verifyLeaf` is the raw OpenZeppelin check the brief names
  (it is true for the root with an empty proof, and for interior nodes); `claim` additionally
  requires the leaf to be `leafFor(index, msg.sender)`.
- `receive()` accepts optional native ETH and emits `Received`. The only way out is the sweep.
- `sweepAfterExpiry(address payable to)` sends the whole ETH balance to `to`. It is `nonReentrant`
  (OpenZeppelin `ReentrancyGuard`), only `owner()` may call it, and only when `now >= EXPIRES_AT`.
  It reverts on `to == 0` (`ZeroRecipient`), on `to == address(this)` (`SelfRecipient`), and with `SweepFailed` if the recipient refuses the ETH. It emits `Swept`.
  There is no other admin power.

## Assumptions and known limitations (read before publishing the tree)

- **Leaf format (requester must confirm).** `claim` binds the leaf to the index and the sender: the
  only accepted leaf is the OpenZeppelin `StandardMerkleTree` leaf of `["uint256","address"]` values
  `[index, account]`, i.e. `keccak256(bytes.concat(keccak256(abi.encode(index, account))))`, with
  sorted-pair keccak256 interior nodes (`StandardMerkleTree.of(values, ["uint256","address"])` in
  `@openzeppelin/merkle-tree`). This stops the root, interior nodes, a leaf replayed under another
  index and calldata copied by another sender (front-running) from occupying an index. **The tree
  behind `MERKLE_ROOT` must have been built with exactly this encoding**, otherwise every genuine
  claim reverts `InvalidProof`; the tree is not in this repository, so this is unverified here and
  the requester must confirm it before launch. Each claimant must send `claim` from the account in
  their leaf. The tree should also have more than one leaf.
- Timestamps can be nudged a few seconds by block builders. That is acceptable for a 24-hour window.
- `owner()` is a constant, so ownership cannot be transferred. If the owner key is lost, any ETH sent
  to the contract stays locked forever. The constant was chosen because the brief requires zero
  constructor arguments.

## Operational responsibilities

- **Requester / owner (`0x293a…CEf3`):** publish the Merkle tree and proofs whose root is
  `MERKLE_ROOT`, tell claimants the leaf format and the window, and after `EXPIRES_AT` optionally call
  `sweepAfterExpiry(to)` to recover any ETH someone sent.
- **IMD launch:** deploys the built bytecode through its factory on Sepolia. This work does not
  deploy, broadcast or sign anything. `script/Deploy.s.sol` is a reviewable local rehearsal, and a
  test calls its `deploy()`.
- Nothing has to be configured after launch. There are no setters.

## After launch

Nothing has to be set. Optional: after 2027-01-01T03:00:00Z the owner may call
`sweepAfterExpiry(to)`.

## Checks

```
forge build
FOUNDRY_FUZZ_SEED=0x24dd8278299acc9087153bcd37b3a43f0565d7c9beb5b2e55d0a6383d922fdbb forge test
forge fmt --check
```

`test/TimeLockMerkleDropH10.t.sol` has unit, fuzz and `vm.warp` tests. They cover a revert at
`UNLOCK_AT - 1`, valid claims at `UNLOCK_AT` and `EXPIRES_AT - 1`, a duplicate-claim revert, a revert
at `EXPIRES_AT`, an invalid proof, the root / an interior node / a replayed or copied leaf refused, bitmap isolation between indices, and the sweep: before expiry,
a caller who is not the owner, a zero recipient, the contract itself as recipient, a recipient that refuses ETH, and an attempt to
re-enter. They also check the deployed contract's constants and the deploy script's output.
Claim-path tests use a harness of the same base contract built with a test Merkle tree, because no
proofs for the production root were provided. Tests passing is not a security audit. An independent
review should look at this before anything relies on it.
