import StateMachine

namespace Emails

/-- Two users with the same email must have the same partition key. -/
def UniqueEmails (users : List User) : Prop :=
  ∀ u ∈ users, ∀ v ∈ users, u.email = v.email → u.pk = v.pk

end Emails
