import UniquenessInvariant

namespace Emails

-- Lean 4.19 marks `grind` as experimental. Its proofs are checked by the kernel.
set_option grind.warning false

/-- The user and lookup items agree for each create attempt that can commit. -/
structure LookupInvariant (s : TableState) (u : User) : Prop where
  lookupRequiresCreate : s.lookupItems u.email = some u → s.didBeginCreate u
  reservationRequiresCreate : s.didReserveEmail u → s.didBeginCreate u
  reservedPendingUserHasLookup : s.didReserveEmail u → s.userItems u.pk = some (.pending u) →
    s.lookupItems u.email = some u
  committedUserHasLookup : ∀ pk, s.userItems pk = some (.committed u) →
    u.pk = pk ∧ s.lookupItems u.email = some u

/-- Each DynamoDB operation preserves the lookup needed by a pending or committed user. -/
theorem Step.preservesLookupInvariant {s t : TableState} (step : Step s t)
    (lookupInvariant : ∀ u, LookupInvariant s u) (v : User) : LookupInvariant t v := by
  obtain ⟨_, _, _, _⟩ := lookupInvariant v
  cases step <;> constructor <;> simp only [setItem, TableState.cancelled] at * <;> grind

theorem Reachable.lookupInvariant {s : TableState} (reachable : Reachable s) :
    ∀ u, LookupInvariant s u := by
  induction reachable with
  | initial => intro u; constructor <;> simp [emptyTable]
  | next _ step ih => exact step.preservesLookupInvariant ih

theorem getHasMatchingLookup {s : TableState} (reachable : Reachable s) {pk : String} {u : User}
    (getResult : get s pk = some u) : s.lookupItems u.email = some u := by
  have userItem : s.userItems pk = some (.committed u) := by
    unfold get at getResult
    split at getResult <;> grind
  exact ((reachable.lookupInvariant u).committedUserHasLookup pk userItem).2

/-- Users returned by `get` in a single reachable table state have unique emails. -/
theorem reachableUniqueEmails {s : TableState} (reachable : Reachable s) (pks : List String) :
    UniqueEmails (pks.filterMap (get s)) := by
  intro u hu v hv sameEmail
  obtain ⟨_, _, readU⟩ := List.mem_filterMap.mp hu
  obtain ⟨_, _, readV⟩ := List.mem_filterMap.mp hv
  have lookupU := getHasMatchingLookup reachable readU
  have lookupV := getHasMatchingLookup reachable readV
  rw [sameEmail, lookupV] at lookupU
  exact congrArg User.pk (Option.some.inj lookupU).symm

/-- Fresh etags prevent a cancelled attempt from ever becoming pending or committed again. -/
theorem Step.preservesCancelled {s t : TableState} (step : Step s t) {u : User}
    (cancelled : s.cancelled u) : t.cancelled u := by
  cases step <;> simp only [TableState.cancelled, setItem] at cancelled ⊢ <;> grind

/-- Without interference, cancel if still pending, then release the lookup. -/
theorem canReclaimUncommittedReservation {s : TableState} (reachable : Reachable s) {u : User}
    (matchingLookup : s.lookupItems u.email = some u) (uncommitted : get s u.pk ≠ some u) :
    ∃ t f, (t = s ∨ Step s t) ∧ Step t f ∧ f.lookupItems u.email = none ∧ f.cancelled u := by
  have began := (reachable.lookupInvariant u).lookupRequiresCreate matchingLookup
  have prepareRelease : ∃ t, (t = s ∨ Step s t) ∧ t.cancelled u ∧ t.lookupItems u.email = some u := by
    by_cases pending : s.userItems u.pk = some (.pending u)
    · exact ⟨_, .inr (.deletePendingUser u pending), by simp [TableState.cancelled, setItem, began],
        matchingLookup⟩
    · have notCommitted : s.userItems u.pk ≠ some (.committed u) := by
        intro committed
        exact uncommitted (by simp [get, committed])
      exact ⟨s, .inl rfl, ⟨began, pending, notCommitted⟩, matchingLookup⟩
  obtain ⟨t, first, canRelease, stillMatches⟩ := prepareRelease
  exact ⟨t, _, first, .deleteLookupItem u canRelease stillMatches, by simp [setItem], canRelease⟩

end Emails
