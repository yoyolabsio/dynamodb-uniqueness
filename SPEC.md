# Kotlin example for cross-region unique handles

## Contract

Run the same Kotlin service in two writable AWS regions. Each instance uses its local replica of one DynamoDB global table configured for multi-region strong consistency (MRSC).

Each user has an immutable string partition key (PK), an opaque `etag` for optimistic concurrency control (OCC), and a mutable string called a handle. Store these as `pk`, `etag`, and `handle`. Each successful `create` writes one user item and one lookup item.

At any time, at most one user across all regions may own a given handle. A handle must be a non-empty string and cannot be `null`. Both `create` and `update` reject the empty string. A successful `update` frees the old handle for reuse only if the handle changes. A successful `delete` frees the current handle for reuse.

```kotlin
data class User(val pk: String, val etag: String, val handle: String)

interface UserRepository {
    suspend fun create(pk: String, handle: String): User
    suspend fun get(pk: String): User?
    suspend fun lookup(handle: String): User?
    suspend fun update(pk: String, etag: String, handle: String): User
    suspend fun delete(pk: String, etag: String)
}
```

Both `get` and `lookup` return `null` if no matching user exists. A read in either region must reflect the latest successful write (`create`, `update`, or `delete`) to the requested PK or handle across both regions as of the start of the read. If a write is concurrent with the read, the read may reflect the state before or after that write. The user returned by `lookup` must always own the requested handle.

`create` rejects an occupied PK with `AlreadyExists`. Both `create` and `update` reject a handle owned by another user with `AlreadyExists`. The error message must distinguish a PK conflict from a handle conflict.

Both `update` and `delete` fail with `NotFound` if the user does not exist or `StaleEtag` if the `etag` does not match. A rejected `update` leaves the handle unchanged. Each successful `create` or `update` generates a fresh UUID as the `etag`, even when reusing a deleted user's PK or keeping the same handle.

## Lookup items

Use a single-table design with distinct key prefixes for user and lookup items in the same MRSC table. All repository reads use `GetItem` with `ConsistentRead = true`. All writers follow this protocol.

| Item key | Internal fields |
| --- | --- |
| `USER#<pk>` | User with `etag` and `handle` |
| `LOOKUP#<handle>` | `userPk` and `etag` |

## Integration tests

- Create only simple acceptance tests for all operations. Race conditions and properties about concurrency will be verified in Lean by formal proofs.
- Use a DynamoDB container for integration tests.
