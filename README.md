# Epoch

Time-locked Bitcoin liquidity pool for the Stacks blockchain. Epoch provides programmable release schedules for vesting, escrow, and staged settlements, allowing teams and individuals to lock STX and release it on deterministic block-height-based schedules.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Architecture](#architecture)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [Vesting Pool](#vesting-pool)
  - [Staged Settlement Pool](#staged-settlement-pool)
  - [Escrow](#escrow)
  - [Pool Lifecycle](#pool-lifecycle)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants and Limits](#constants-and-limits)
- [Installation](#installation)
- [Testing](#testing)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)

---

## Overview

Epoch is a Clarity 2+ smart contract deployed on the Stacks blockchain that enables three distinct time-locked fund management primitives:

- **Vesting pools** — linear vesting schedules with optional cliff periods for multiple beneficiaries
- **Staged settlement pools** — discrete tranches released at specific block heights for a single beneficiary
- **Escrow** — trust-minimized bilateral escrow with a neutral arbiter and a time-based refund mechanism

All pools operate in STX. Protocol fees are collected at pool or escrow creation time and accumulate until withdrawn by the contract owner.

---

## Features

- Linear vesting with configurable cliff, start, and end block heights
- Up to 50 beneficiaries per vesting pool, each with an independent allocation
- Staged settlement with up to 24 discrete tranches per pool, each with its own unlock height and amount
- Time-locked escrow with depositor, beneficiary, and arbiter roles
- Dispute resolution flow allowing either party to escalate and an arbiter to adjudicate
- Protocol fee configurable up to 5% (500 basis points), collected at deposit time
- Emergency pause mechanism that halts all state-changing user operations
- Unallocated balance recovery when a creator deactivates a pool
- On-chain events emitted via `print` for every state transition
- Read-only helpers exposing claimable amounts, vesting progress in basis points, and stage unlock status

---

## Architecture

Epoch organizes on-chain state across six data maps and several data variables.

**Data maps**

| Map | Key | Purpose |
|---|---|---|
| `pools` | `pool-id` | Core pool metadata for vesting and staged pools |
| `pool-beneficiaries` | `pool-id`, `beneficiary` | Per-beneficiary allocation and claim state |
| `pool-stages` | `pool-id`, `stage-index` | Individual tranche definitions for staged pools |
| `pool-stage-count` | `pool-id` | Running count of stages added to a pool |
| `pool-beneficiary-count` | `pool-id` | Running count of beneficiaries added to a pool |
| `escrows` | `escrow-id` | Full escrow record including state machine |
| `depositor-escrow-count` | `depositor` | Per-depositor escrow count for external indexing |

**Pool types**

| Constant | Value | Description |
|---|---|---|
| `POOL-TYPE-VESTING` | 1 | Linear vesting with cliff |
| `POOL-TYPE-ESCROW` | 2 | Reserved for future token escrow extension |
| `POOL-TYPE-STAGED` | 3 | Discrete tranche settlement |

**Escrow states**

| Constant | Value | Description |
|---|---|---|
| `ESCROW-STATE-ACTIVE` | 1 | Funds are locked and awaiting action |
| `ESCROW-STATE-RELEASED` | 2 | Funds sent to beneficiary |
| `ESCROW-STATE-REFUNDED` | 3 | Funds returned to depositor |
| `ESCROW-STATE-DISPUTED` | 4 | Dispute raised; awaiting arbiter resolution |

---

## Contract Functions

### Admin Functions

---

#### `set-paused`

```clarity
(define-public (set-paused (paused bool)))
```

Pauses or unpauses all user-facing state-changing operations. When paused, calls to create, claim, release, refund, or dispute will fail with `ERR-PAUSED`.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause, `false` to unpause |

**Authorization** — contract owner only

**Returns** `(ok bool)`

---

#### `set-protocol-fee`

```clarity
(define-public (set-protocol-fee (fee-bp uint)))
```

Updates the protocol fee expressed in basis points. The maximum allowed value is 500 (5%).

**Parameters**

| Name | Type | Description |
|---|---|---|
| `fee-bp` | `uint` | New fee in basis points (0–500) |

**Authorization** — contract owner only

**Returns** `(ok uint)` — the new fee value

---

#### `set-fee-recipient`

```clarity
(define-public (set-fee-recipient (recipient principal)))
```

Changes the principal that receives accumulated protocol fees when `collect-fees` is called.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `recipient` | `principal` | Stacks address of the new fee recipient |

**Authorization** — contract owner only

**Returns** `(ok principal)`

---

#### `collect-fees`

```clarity
(define-public (collect-fees))
```

Transfers the entire accumulated protocol fee balance to the current `fee-recipient`. Resets the internal `total-fees-collected` counter to zero.

**Authorization** — contract owner only

**Returns** `(ok uint)` — the amount of STX transferred

---

### Vesting Pool

---

#### `create-vesting-pool`

```clarity
(define-public (create-vesting-pool
  (total-amount  uint)
  (cliff-height  uint)
  (start-height  uint)
  (end-height    uint)
  (metadata      (string-ascii 128))))
```

Creates a new linear vesting pool. The caller transfers `total-amount` STX into the contract at creation time. The protocol fee is deducted from the deposit; the net amount is available for allocation to beneficiaries.

Block height constraints must satisfy: `start-height >= current-block-height`, `cliff-height >= start-height`, and `end-height > cliff-height`.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `total-amount` | `uint` | Gross STX amount to deposit (in micro-STX) |
| `cliff-height` | `uint` | Block height before which no vesting occurs |
| `start-height` | `uint` | Block height at which linear vesting begins |
| `end-height` | `uint` | Block height at which vesting is fully complete |
| `metadata` | `(string-ascii 128)` | Arbitrary label or reference string |

**Returns** `(ok uint)` — the new pool ID

**Emits** `vesting-pool-created`

---

#### `add-vesting-beneficiary`

```clarity
(define-public (add-vesting-beneficiary
  (pool-id   uint)
  (who       principal)
  (allocated uint)))
```

Registers a beneficiary in an existing vesting pool and reserves a portion of the net pool balance for them. The cumulative sum of all beneficiary allocations cannot exceed the net pool amount. A beneficiary address can only be registered once per pool.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `pool-id` | `uint` | ID of the target vesting pool |
| `who` | `principal` | Stacks address of the beneficiary |
| `allocated` | `uint` | STX amount reserved for this beneficiary |

**Authorization** — pool creator only

**Returns** `(ok true)`

**Emits** `beneficiary-added`

---

#### `claim-vested`

```clarity
(define-public (claim-vested (pool-id uint)))
```

Called by a registered beneficiary to withdraw their currently vested but unclaimed STX. The vested amount is computed linearly as `allocated * elapsed / duration` where `elapsed = current-height - start-height` and `duration = end-height - start-height`. Nothing is claimable before the cliff height.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `pool-id` | `uint` | ID of the vesting pool |

**Returns** `(ok uint)` — the amount of STX transferred to the caller

**Emits** `vested-claimed`

---

### Staged Settlement Pool

---

#### `create-staged-pool`

```clarity
(define-public (create-staged-pool
  (beneficiary   principal)
  (total-amount  uint)
  (metadata      (string-ascii 128))))
```

Creates a staged settlement pool with a single named beneficiary. The caller deposits the full `total-amount` up-front. Discrete tranches are added separately via `add-stage`. The protocol fee is deducted at creation.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `beneficiary` | `principal` | Stacks address that will claim the stages |
| `total-amount` | `uint` | Gross STX amount to deposit |
| `metadata` | `(string-ascii 128)` | Arbitrary label or reference string |

**Returns** `(ok uint)` — the new pool ID

**Emits** `staged-pool-created`

---

#### `add-stage`

```clarity
(define-public (add-stage
  (pool-id       uint)
  (unlock-height uint)
  (stage-amount  uint)))
```

Appends a new tranche to a staged pool. Stages are indexed sequentially starting at zero. The unlock height must be in the future relative to the current block. The cumulative sum of all stage amounts cannot exceed the net pool balance. A maximum of 24 stages per pool is enforced.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `pool-id` | `uint` | ID of the target staged pool |
| `unlock-height` | `uint` | Block height after which this stage becomes claimable |
| `stage-amount` | `uint` | STX amount for this tranche |

**Authorization** — pool creator only

**Returns** `(ok uint)` — the zero-based index of the newly added stage

**Emits** `stage-added`

---

#### `claim-stage`

```clarity
(define-public (claim-stage (pool-id uint) (stage-index uint)))
```

Called by the pool beneficiary to claim a specific stage once its unlock height has been reached. Each stage can only be claimed once.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `pool-id` | `uint` | ID of the staged pool |
| `stage-index` | `uint` | Zero-based index of the stage to claim |

**Returns** `(ok uint)` — the STX amount transferred

**Emits** `stage-claimed`

---

### Escrow

---

#### `create-escrow`

```clarity
(define-public (create-escrow
  (beneficiary   principal)
  (arbiter       principal)
  (amount        uint)
  (unlock-height uint)
  (metadata      (string-ascii 128))))
```

Creates a new time-locked escrow. The caller (depositor) transfers `amount` STX into the contract. After `unlock-height`, the depositor may reclaim funds if the escrow was not already released. The arbiter is an optional neutral third party who can release, refund, or resolve disputes at any time while the escrow is active. The beneficiary cannot be the same address as the depositor.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `beneficiary` | `principal` | Address that receives funds on release |
| `arbiter` | `principal` | Neutral party authorized to resolve disputes |
| `amount` | `uint` | Gross STX amount to deposit |
| `unlock-height` | `uint` | Block height after which depositor may self-refund |
| `metadata` | `(string-ascii 128)` | Arbitrary label or reference string |

**Returns** `(ok uint)` — the new escrow ID

**Emits** `escrow-created`

---

#### `release-escrow`

```clarity
(define-public (release-escrow (escrow-id uint)))
```

Transfers the escrowed funds to the beneficiary. Can be called by the depositor (confirming delivery) or the arbiter (resolving a dispute in the beneficiary's favor). The escrow must be in `ACTIVE` or its state must not already be closed.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to release |

**Authorization** — depositor or arbiter

**Returns** `(ok true)`

**Emits** `escrow-released`

---

#### `refund-escrow`

```clarity
(define-public (refund-escrow (escrow-id uint)))
```

Returns the escrowed funds to the depositor. The depositor may call this only after `unlock-height` has passed. The arbiter may call this at any time to resolve a dispute in the depositor's favor.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to refund |

**Authorization** — depositor (after unlock) or arbiter (any time)

**Returns** `(ok true)`

**Emits** `escrow-refunded`

---

#### `dispute-escrow`

```clarity
(define-public (dispute-escrow (escrow-id uint)))
```

Flags an active escrow as disputed, signaling the arbiter to intervene. Either the depositor or the beneficiary may raise a dispute. Once disputed, only the arbiter can move the escrow to a terminal state.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to dispute |

**Authorization** — depositor or beneficiary

**Returns** `(ok true)`

**Emits** `escrow-disputed`

---

#### `resolve-dispute`

```clarity
(define-public (resolve-dispute (escrow-id uint) (release bool)))
```

Allows the arbiter to resolve a disputed escrow. Passing `true` for `release` sends funds to the beneficiary; passing `false` returns funds to the depositor. The escrow must be in the `DISPUTED` state.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the disputed escrow |
| `release` | `bool` | `true` to release to beneficiary, `false` to refund depositor |

**Authorization** — arbiter only

**Returns** `(ok true)`

**Emits** `dispute-resolved`

---

### Pool Lifecycle

---

#### `deactivate-pool`

```clarity
(define-public (deactivate-pool (pool-id uint)))
```

Marks a pool as inactive and returns any unallocated STX (pool balance minus all committed allocations or stage amounts) to the creator. Beneficiaries retain the ability to claim previously allocated and vested amounts even after deactivation is not supported once inactive — deactivation should be done only when the pool is no longer needed or before any claims occur.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `pool-id` | `uint` | ID of the pool to deactivate |

**Authorization** — pool creator only

**Returns** `(ok uint)` — the unallocated STX amount returned to the creator

**Emits** `pool-deactivated`

---

### Read-Only Functions

---

#### `get-pool`

```clarity
(define-read-only (get-pool (pool-id uint)))
```

Returns the full pool record for the given pool ID, or `none` if not found.

---

#### `get-pool-beneficiary`

```clarity
(define-read-only (get-pool-beneficiary (pool-id uint) (who principal)))
```

Returns the beneficiary record (allocated amount, claimed amount, last claim height) for the given pool and address.

---

#### `get-pool-stage`

```clarity
(define-read-only (get-pool-stage (pool-id uint) (stage-index uint)))
```

Returns the stage record (unlock height, amount, claimed flag, claimed-at height) for the given pool and stage index.

---

#### `get-pool-stage-count`

```clarity
(define-read-only (get-pool-stage-count (pool-id uint)))
```

Returns the number of stages defined for a staged pool.

---

#### `get-pool-beneficiary-count`

```clarity
(define-read-only (get-pool-beneficiary-count (pool-id uint)))
```

Returns the number of beneficiaries registered in a vesting pool.

---

#### `get-escrow`

```clarity
(define-read-only (get-escrow (escrow-id uint)))
```

Returns the full escrow record for the given escrow ID.

---

#### `get-claimable-vested`

```clarity
(define-read-only (get-claimable-vested (pool-id uint) (who principal)))
```

Returns the amount of STX currently claimable by a vesting beneficiary based on the linear vesting formula applied at the current block height.

**Returns** `(ok uint)` or an error if the pool or beneficiary does not exist.

---

#### `get-stage-status`

```clarity
(define-read-only (get-stage-status (pool-id uint) (stage-index uint)))
```

Returns a map describing the current state of a specific stage including whether it is currently claimable.

**Returns**

```
{
  claimable:     bool,
  stage-amount:  uint,
  unlock-height: uint,
  claimed:       bool,
  claimed-at:    uint
}
```

---

#### `get-vesting-progress`

```clarity
(define-read-only (get-vesting-progress (pool-id uint) (who principal)))
```

Returns a comprehensive breakdown of a beneficiary's vesting state in basis-point precision.

**Returns**

```
{
  allocated:     uint,   ;; total allocated to this beneficiary
  vested:        uint,   ;; amount vested so far
  claimed:       uint,   ;; amount already withdrawn
  claimable:     uint,   ;; vested minus claimed
  pct-vested-bp: uint,   ;; percentage vested in basis points (10000 = 100%)
  cliff-reached: bool,
  fully-vested:  bool
}
```

---

#### `is-stage-unlocked`

```clarity
(define-read-only (is-stage-unlocked (pool-id uint) (stage-index uint)))
```

Returns `(ok true)` if the current block height is at or past the stage's unlock height, `(ok false)` otherwise.

---

#### `get-contract-info`

```clarity
(define-read-only (get-contract-info))
```

Returns global contract metadata and counters.

**Returns**

```
{
  owner:                principal,
  paused:               bool,
  protocol-fee-bp:      uint,
  fee-recipient:        principal,
  total-fees-collected: uint,
  pool-count:           uint,
  escrow-count:         uint
}
```

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-AUTHORIZED` | Caller is not permitted to perform this action |
| u101 | `ERR-POOL-NOT-FOUND` | No pool exists with the given ID |
| u102 | `ERR-SCHEDULE-NOT-FOUND` | Schedule record not found |
| u103 | `ERR-ALREADY-EXISTS` | Beneficiary already registered in this pool |
| u104 | `ERR-INVALID-AMOUNT` | Amount is zero or exceeds pool balance |
| u105 | `ERR-INVALID-PARAMS` | One or more parameters violate constraints |
| u106 | `ERR-LOCKED` | Funds are still within the lock period |
| u107 | `ERR-NOTHING-TO-CLAIM` | Claimable amount is zero |
| u108 | `ERR-POOL-INACTIVE` | The pool has been deactivated |
| u109 | `ERR-BENEFICIARY-NOT-FOUND` | Caller is not a beneficiary of this pool |
| u110 | `ERR-ESCROW-NOT-FOUND` | No escrow exists with the given ID |
| u111 | `ERR-ESCROW-ALREADY-CLOSED` | Escrow is not in the active or disputed state |
| u112 | `ERR-ESCROW-NOT-EXPIRED` | Unlock height has not been reached |
| u113 | `ERR-TRANSFER-FAILED` | STX transfer returned an error |
| u114 | `ERR-OVERFLOW` | Arithmetic overflow |
| u115 | `ERR-ZERO-STAGES` | Stage count is zero |
| u116 | `ERR-MAX-STAGES-EXCEEDED` | Pool already has 24 stages |
| u117 | `ERR-STAGE-NOT-FOUND` | No stage exists at the given index |
| u118 | `ERR-STAGE-ALREADY-CLAIMED` | Stage has already been claimed |
| u119 | `ERR-CLIFF-NOT-REACHED` | Current block height is before the cliff |
| u120 | `ERR-PAUSED` | Contract is paused |
| u121 | `ERR-DEPOSIT-LIMIT` | Deposit exceeds the maximum allowed (10,000 BTC in sats) |

---

## Constants and Limits

| Constant | Value | Description |
|---|---|---|
| `MAX-STAGES` | 24 | Maximum stages per staged pool |
| `MAX-BENEFICIARIES` | 50 | Maximum beneficiaries per vesting pool |
| `BASIS-POINTS` | 10,000 | Denominator used for percentage calculations |
| `MAX-DEPOSIT` | 1,000,000,000,000 | Maximum single deposit in micro-STX (10,000 BTC) |
| `protocol-fee-bp` (default) | 50 | Default protocol fee of 0.5% |

---

## Installation

Epoch uses [Clarinet](https://github.com/hirosystems/clarinet) for local development and testing.

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet#installation) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for TypeScript tests, optional)
- [Git](https://git-scm.com/)

### Setup

Clone the repository and initialize a new Clarinet project if you have not already done so.

```bash
git clone https://github.com/your-org/epoch.git
cd epoch
```

If starting from scratch, create the Clarinet project structure:

```bash
clarinet new epoch
cd epoch
```

Place `epoch.clar` inside the `contracts/` directory:

```bash
cp epoch.clar contracts/epoch.clar
```

Register the contract in `Clarinet.toml`:

```toml
[contracts.epoch]
path = "contracts/epoch.clar"
clarity_version = 2
epoch = "2.5"
```

Verify the contract compiles without errors:

```bash
clarinet check
```

---

## Testing

### Clarinet Console

Launch an interactive REPL session pre-loaded with the contract:

```bash
clarinet console
```

Example: create a vesting pool from the console

```clarity
;; Get the current block height
stacks-block-height

;; Create a vesting pool starting at block 10, cliff at 20, ending at 100
(contract-call? .epoch create-vesting-pool u1000000 u20 u10 u100 "team-vesting")

;; Add a beneficiary
(contract-call? .epoch add-vesting-beneficiary u1 'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG u500000)

;; Check vesting progress
(contract-call? .epoch get-vesting-progress u1 'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG)
```

### Unit Tests

Write tests in the `tests/` directory using Clarinet's Vitest integration:

```bash
clarinet test
```

To run a specific test file:

```bash
clarinet test tests/epoch.test.ts
```

### Code Coverage

```bash
clarinet test --coverage
```

---

## Deployment

### Devnet (Local)

Start a local Stacks devnet:

```bash
clarinet devnet start
```

Deploy all contracts defined in `Clarinet.toml` to devnet automatically. The devnet configuration is found in `settings/Devnet.toml`.

### Testnet

1. Fund a Stacks testnet address via the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Configure your deployer account in `settings/Testnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twenty four word mnemonic phrase goes here ..."
```

3. Deploy to testnet:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

4. Confirm deployment on the [Stacks Explorer](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

### Mainnet

1. Ensure your mainnet deployer account holds enough STX to cover the transaction fee and any initial deposits.

2. Configure your deployer account in `settings/Mainnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twenty four word mnemonic phrase goes here ..."
```

3. Generate and review the deployment plan:

```bash
clarinet deployments generate --mainnet
```

4. Inspect the generated plan in `deployments/` to verify contract names, fees, and order.

5. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

6. Verify on the [Stacks Explorer](https://explorer.hiro.so/) that the contract is deployed and the source code is readable.

---

## Security Considerations

**Protocol fee deduction at deposit time** — Fees are subtracted from the gross deposit when a pool or escrow is created. Beneficiary allocations and stage amounts are always defined against the net balance. Do not pass the gross amount to `add-vesting-beneficiary` or `add-stage`; use the net amount returned from `get-pool`.

**Block height as a time source** — All time-locking is based on Stacks block heights, not wall-clock time. Block times on the Stacks mainnet average approximately 10 minutes but can vary. Build UIs and integrations accordingly and avoid presenting block heights as precise timestamps.

**Single-contract owner key** — `CONTRACT-OWNER` is set permanently to `tx-sender` at deploy time. This is not updatable. Protect the deployer private key. Consider deploying from a multisig wallet or using a DAO-controlled principal if decentralization is required.

**Maximum deposit enforced** — Individual deposits are capped at `MAX-DEPOSIT` (1,000,000,000,000 micro-STX). This does not limit the aggregate value locked across all pools.

**Arbiter trust** — Escrow arbiiter addresses are trusted to act honestly. The arbiter can release funds to the beneficiary or refund the depositor at any time during an active or disputed escrow. Choose arbiter principals carefully and document their role off-chain before creating an escrow.

**No token support in current version** — All pools and escrows operate exclusively in STX. The `token-contract` field is reserved for future SIP-010 fungible token support and is always `none` in the current implementation.

**Audit status** — This contract has not been formally audited. Use in production at your own risk. A professional security audit is strongly recommended before deploying with significant funds.