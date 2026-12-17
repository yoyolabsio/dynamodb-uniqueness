# Example app to show DynamoDB uniqueness constraint

## Contract

Run the same Kotlin service in two writable AWS regions (active-active). Each instance uses its local replica of one DynamoDB global table configured for multi-region strong consistency (MRSC).

Each user has an immutable string partition key (PK), an opaque [ETag](https://en.wikipedia.org/wiki/HTTP_ETag) for optimistic concurrency control (OCC), and a mutable email address. Store these as `pk`, `etag`, and `email`. Each successful `create` operation writes one user item and one lookup item.

At any time, at most one user across all regions may own a given email address. An email address must be a non-empty string and cannot be `null`. Both `create` and `update` reject the empty string. A successful `update` frees the old email for reuse only if the email has changed successfully. A successful `delete` frees the current email for reuse.

```kotlin
data class User(val pk: String, val etag: String, val email: String)

interface UserRepository {
    suspend fun create(pk: String, email: String): User
    suspend fun get(pk: String): User?
    suspend fun lookup(email: String): User?
    suspend fun update(pk: String, etag: String, email: String): User
    suspend fun delete(pk: String, etag: String)
}
```

Both `get` and `lookup` return `null` if no matching user exists. A read in either region must reflect the latest successful write (`create`, `update`, or `delete`) to the requested PK or email across both regions as of the start of the read. If a write is concurrent with the read, the read may reflect the state before or after that write. The user returned by `lookup` must always own the requested email.

`create` rejects an occupied PK with `AlreadyExists`. Both `create` and `update` reject an email owned by another user with `AlreadyExists`. The error message must distinguish a PK conflict from an email conflict.

Both `update` and `delete` fail with `NotFound` if the user does not exist or `StaleEtag` if the `etag` does not match. A rejected `update` leaves the email unchanged. Each successful `create` or `update` generates a fresh UUID as the `etag`, even when reusing a deleted user's PK or keeping the same email address.

## Table design

Use a single-table design with distinct key prefixes for user and lookup items in the same MRSC table. All repository reads use `GetItem` with `ConsistentRead = true`. All writers follow this protocol.

| Item key | Internal fields |
| --- | --- |
| `USER#<pk>` | User with `etag` and `email` |
| `LOOKUP#<email>` | `userPk` (owner of lookup key) and `etag` |

## Deletion and recovery

A successful `delete` must physically remove the user item and its lookup item from DynamoDB. A successful email change must physically remove the old lookup item. Do not retain tombstones or soft-deleted items, as we don't want the database to grow indefinitely.

A failed or interrupted write, including a process crash after reserving an email, must not permanently block reuse of an unowned email. A later `create` or `update` must be able to reclaim an abandoned reservation without manual cleanup. A delayed writer must not be able to commit ownership after its email reservation has been reclaimed.

## Designing for email uniqueness

### Constraints

- Both regions accept writes through their local MRSC replicas. Use single-item conditional writes for coordination. [MRSC does not support transactions or TTL](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/global-tables-mrsc.html). We cannot use DynamoDB transactions, as we want to use MRSC in order to achieve zero RPO in case of failover scenarios between regions.
- Store coordination state as attributes on the user and lookup items only. Do not write separate lock, transaction, or recovery items. An operation may write the same item more than once.
- Use only strongly consistent `GetItem` reads. Recovery must work on demand without scans, background cleanup, or manual intervention.
- A writer may crash or pause indefinitely between any two DynamoDB operations. Correctness must be independent of clock synchronization and elapsed time.

### Why the naive solution fails

Suppose a writer reserves an email with `PutItem` conditioned on `attribute_not_exists(pk)` and then writes the user item.

![Writer A pauses after reserving alice@example.com. Writer B reclaims alice@example.com and commits. A resumes and commits too, leaving both users with the same email address.](svg/email-reclamation.svg)

| Step | Writer A | Writer B |
| --- | --- | --- |
| 1 | Reserves `alice@example.com` for user A and pauses. | |
| 2 | | Finds no committed owner and reclaims `alice@example.com`. |
| 3 | | Commits user B with email `alice@example.com`. |
| 4 | Resumes and commits user A with email `alice@example.com`. | |

Both users now own `alice@example.com`, which would violate the uniqueness property.

## Integration tests

- Create only simple acceptance tests for all operations. Race conditions and properties about concurrency will be verified in Lean by formal proofs.
- Use a DynamoDB container for integration tests.
