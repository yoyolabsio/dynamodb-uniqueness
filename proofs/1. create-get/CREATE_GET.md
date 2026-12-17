# 1. Create and get

To keep it simple, we only allow DynamoDB `create(pk, email)` and `get(pk)` operations in this proof. Committed users and
their lookups are immutable, i.e. they cannot be updated or deleted. 

A user owns an `email` when its user item is in state `COMMITTED`. Until then, another
writer can cancel the attempt and reclaim the same `email`. **Commit and cancellation both require the same
pending user item.** Whichever succeeds first prevents the other from succeeding.

Both regions use their local replica of the same
[DynamoDB MRSC table](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/global-tables-mrsc.html) for reads and writes. All reads use strongly consistent
`GetItem`.

## Creating a user

Reject an empty email address. Generate a fresh UUID `X` for this attempt to create
user `A` with email `alice@example.com`. Use it as the etag on both items.

| Step | DynamoDB operation | Condition on that item |
| --- | --- | --- |
| 1. Begin | Put `USER#A` with `email=alice@example.com, etag=X, state=PENDING` | Key absent |
| 2. Reserve | Put `LOOKUP#alice@example.com` with `userPk=A, etag=X` | Key absent |
| 3. Commit | Set `state=COMMITTED` on `USER#A` | `state=PENDING AND etag=X AND email=alice@example.com` |

Start each DynamoDB operation only after confirming that the previous one succeeded.
Return the user after commit. A successful create takes three writes.

`get(A)` returns `USER#A` only if its state is `COMMITTED` and
returns `null` for a pending or absent user item. The commit is the instant the user
becomes visible to a `get` operation. A pending user can try to claim an email that another user owns.

## Recovering from a conflict

On a failed condition, read the conflicting item again. If it disappeared,
retry the relevant step. Never treat a transient write conflict between regions
as evidence that a key is occupied.

### The PK is occupied

Trying to `create` an already committed user returns an `AlreadyExists` for that PK. If the user is pending, first cancel the existing attempt (i.e. conditionally delete the pending user item), then remove its lookup item if present and still matching.
Retry the create with a fresh etag. If cancellation loses a race, reread the
user before deciding what to do.

### The email is reserved

Read `LOOKUP#alice@example.com` first. Suppose it contains `(A, X)`. Then read `USER#A`.
The order matters, because once B sees A's email reservation, it knows A's pending user item must already have been created.

| Current user item | Action |
| --- | --- |
| Matching attempt, committed | Keep the lookup. Cancel your own pending attempt and return `AlreadyExists` for the email. |
| Matching attempt, pending | Cancel that attempt. Only after success, release its lookup. |
| Missing or a different attempt | Release the stale lookup. The old attempt cannot recreate its pending item. |

The two conditional deletes are separate DynamoDB operations.

1. **Cancel** by deleting `USER#A` only if
   `state=PENDING AND etag=X AND email=alice@example.com`.
2. **Release** by deleting `LOOKUP#alice@example.com` only if `userPk=A AND etag=X`.

If cancellation fails or its outcome is unknown, reread and apply the table
again. A failed cancellation alone never authorizes release. If release fails,
reread the lookup. After freeing the email, the contender retries its own
conditional reservation. It still needs to win its own commit.

## Pauses, crashes and retries

Two writers call `create` for `alice@example.com`. Both have written their pending user
items, A with etag `X` and B with etag `Y`. A reserves `alice@example.com` and pauses.
B finds the email reserved and starts recovery.

![B reads the lookup and USER#A, cancels A’s pending item, releases the lookup, then reserves alice@example.com and commits. A resumes and its commit fails.](../../svg/concurrent-create.svg)

**Deleting the pending user item prevents A from committing.** B can now
release A’s lookup and compete for the email. Here B wins the reservation
and commits. If A had committed first, B’s conditional delete would have
failed and B would have had to keep A’s lookup.

A writer can also pause or crash at two other points in the protocol.
Recovery must account for both cases.

- **Before reservation.** A cancelled writer can still insert a lookup if its
  delayed `PutItem` operation finds the email free. Its commit will fail. A later writer
  can remove that stale lookup after reading the user.
- **Between cancellation and release.** Another writer can finish cleanup.
  A delayed release cannot remove a newer owner's lookup because it checks
  both the PK and etag.

Never replay the initial put with an old etag after the pending item could
have been deleted. This includes automatic retries of that put. The proof
assumes a globally fresh etag for every new attempt. Reusing an etag could
make a cancelled writer's commit condition true again.

If a response is lost, check the exact attempt before resuming. A matching
committed user item establishes success. A matching pending user item lets the writer
check whether it already holds the lookup. A missing or replaced user after
a known successful begin means the attempt was cancelled. Restart with a
fresh etag. If the outcome of the initial `PutItem` is unknown, the operation
may still complete later. Treat the outcome as uncertain and never retry it
with the same etag. Resolve a matching reservation from the same attempt as
a successful reserve before applying the conflict rules for other writers.

## Lean proof

Run `lake build` in the directory containing this guide and [lakefile.toml](lakefile.toml).
From the repository root, run

```sh
cd 'proofs/1. create-get'
lake build
```

The project uses only Lean's standard distribution, pinned in [lean-toolchain](lean-toolchain).

[StateMachine.lean](StateMachine.lean) models the two key prefixes in one
`TableState`. The map `userItems` uses the user PK. The map `lookupItems` uses
the email. A lookup value uses `User` to group the email from the key with
the stored `userPk` and `etag`.

Each `Step` represents one successful write. Reads, failed conditions and
pauses leave the state unchanged.

| Protocol step | Lean `Step` | DynamoDB operation |
| --- | --- | --- |
| Begin | `putPendingUser` | PutItem on `USER#<pk>` |
| Reserve | `reserveEmail` | PutItem on `LOOKUP#<email>` |
| Commit | `commitUser` | UpdateItem on `USER#<pk>` |
| Cancel | `deletePendingUser` | DeleteItem on `USER#<pk>` |
| Release | `deleteLookupItem` | DeleteItem on `LOOKUP#<email>` |

### Why the proof tracks create history

While A is paused, B can delete items that A successfully wrote. The current
table alone can no longer tell us which steps A completed. Lean records this
history for each create attempt in **ghost state**. These fields exist only
in the proof and are not stored in DynamoDB.

- `didBeginCreate` records that A successfully wrote its pending user item.
  Only then may A try to reserve `alice@example.com`. If B deletes the pending item while
  A is paused, A’s delayed reservation can still succeed because `PutItem`
  checks only whether `LOOKUP#alice@example.com` is absent.
- `didReserveEmail` records that A successfully reserved `alice@example.com`. Only then
  may A try to commit. If B cancels A and reclaims `alice@example.com`, A can still send
  its delayed commit. It fails because `USER#A` no longer contains the
  pending item with etag `X` and email `alice@example.com`.

Lean derives `TableState.cancelled` from the create history and the current
user item. Once an attempt has begun, only cancellation can leave it without
a matching pending or committed item. A recovering writer still reads the
user after finding the lookup to learn whether cancellation already happened.
Once confirmed, cancellation stays valid across delays because the etag
cannot be reused. The delete checks only `userPk` and `etag` on the lookup.

### Proof results

[Proof.lean](Proof.lean) proves the following results from the empty table, which is the initial state of the modeled state machine.

- `Reachable.lookupInvariant` shows that a pending attempt that has reserved its
  email still has the matching lookup item. Every committed user has its matching lookup item.
- `reachableUniqueEmails` proves [the existing invariant](UniquenessInvariant.lean)
  for the users returned by `get` over any list of keys in a reachable state.
  Two users with the same email must match the same single lookup value.
- `canReclaimUncommittedReservation` shows that without interference, a
  contender can free an uncommitted reservation in at most two writes.
  It cancels the user if still pending, then deletes the lookup.
- `Step.preservesCancelled` shows that every write preserves cancellation.
  A delayed commit can never find the matching pending user again.

Uniqueness holds under arbitrary interleaving of concurrent operations. A writer can reclaim
an email without waiting for the original writer. This minimal example neither guarantees nor proves eventual success
(a liveness property) when concurrent writes continue to cancel each other.
It also does not verify a Kotlin client or DynamoDB itself.
