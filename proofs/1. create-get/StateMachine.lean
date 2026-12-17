namespace Emails

/-- A user item stored in DynamoDB, identified by its partition key. -/
structure User where
  pk : String
  etag : String
  email : String

/-- A user item is either `PENDING` or `COMMITTED`. -/
inductive UserItem where
  | pending (user : User)
  | committed (user : User)

/-- Models the structure of a DynamoDB state. -/
structure TableState where
  userItems : String → Option UserItem -- USER#<pk>
  lookupItems : String → Option User   -- LOOKUP#<email>
  -- Needed for the proof history only.
  didBeginCreate : User → Prop
  didReserveEmail : User → Prop

/-- The initial DynamoDB state has no items and no create history. -/
def emptyTable : TableState :=
  ⟨fun _ => none, fun _ => none, fun _ => False, fun _ => False⟩

/--
An attempt is cancelled if it has begun at some point and its user item has since
been deleted.
`didBeginCreate` is needed, otherwise cancelled attempts would also be attempts that never started.
-/
def TableState.cancelled (table : TableState) (user : User) : Prop :=
  table.didBeginCreate user ∧
  table.userItems user.pk ≠ some (.pending user) ∧
  table.userItems user.pk ≠ some (.committed user)

/-- A `get` operation returns only committed users. -/
def get (table : TableState) (pk : String) : Option User :=
  match table.userItems pk with
  | some (.committed user) => some user
  | _ => none

def setItem {α : Type} (items : String → Option α) (key : String) (item : Option α) :=
  fun k => if k = key then item else items k

/--
Each step models one successful single-item DynamoDB operation that transitions from
table state `s` to table state `t`.
-/
inductive Step (table : TableState) : TableState → Prop where
  -- Begin create with a conditional `PutItem` on `USER#<pk>`.
  | putPendingUser (user : User)
      -- `etag` is not taken yet by any other create attempt
      -- (i.e. `etag` is always fresh / randomly unique).
      -- As every create attempt starts with this operation and is tracked in
      -- `didBeginCreate`, an etag is always guaranteed to be unique.
      (freshEtag : ∀ other, table.didBeginCreate other → other.etag ≠ user.etag)
      (pkAvailable : table.userItems user.pk = none) :
      Step table {table with
        userItems := setItem table.userItems user.pk (some (.pending user))
        -- Add the user to the set of creations that have begun.
        -- Only needed for the proof, not stored in DynamoDB.
        didBeginCreate := fun other => table.didBeginCreate other ∨ other = user}
  -- This `PutItem` on `LOOKUP#<email>` can arrive after cancellation.
  | reserveEmail (user : User) (beganCreate : table.didBeginCreate user)
      (emailAvailable : table.lookupItems user.email = none) :
      Step table {table with
        -- Insert lookup item into DynamoDB.
        lookupItems := setItem table.lookupItems user.email (some user)
        -- Records in the proof history that this attempt successfully reserved the email.
        didReserveEmail := fun other => table.didReserveEmail other ∨ other = user}
  -- Even after reclamation, a delayed `UpdateItem` can still reach DynamoDB.
  | commitUser (user : User) (reservedEmail : table.didReserveEmail user)
      (pendingUser : table.userItems user.pk = some (.pending user)) :
      Step table {table with userItems := setItem table.userItems user.pk (some (.committed user))}
  -- Cancel the attempt by deleting its pending user item. A delayed commit
  -- then fails because it requires the same pending item with the same etag.
  | deletePendingUser (user : User) (pendingUser : table.userItems user.pk = some (.pending user)) :
      Step table {table with userItems := setItem table.userItems user.pk none}
  -- After successful cancellation (deleting a pending user), an ongoing attempt
  -- can never commit anymore.
  -- `DeleteItem` checks only the lookup's `userPk` and `etag` so a delayed
  -- delete cannot remove a newer reservation for the same email.
  | deleteLookupItem (user : User) (canRelease : table.cancelled user)
      (matchingLookup : table.lookupItems user.email = some user) :
      Step table {table with lookupItems := setItem table.lookupItems user.email none}

inductive Reachable : TableState → Prop where
  | initial : Reachable emptyTable
  | next {s t : TableState} : Reachable s → Step s t → Reachable t

end Emails
