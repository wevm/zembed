/- A grant identifies the operation, resource and provider together. This model assumes
the host binds those identities correctly and saves the policy with the checkpoint. -/
namespace Sandbox

variable {Resource : Type}
abbrev Policy (α : Type) := α → Prop

def resolve (base run : Option (Policy Resource)) : Policy Resource :=
  match base, run with
  | none, none => fun _ => False
  | some p, none | none, some p => p
  | some p, some q => fun r => p r ∧ q r

theorem ceiling (base : Policy Resource) (run : Option (Policy Resource)) (r : Resource)
    (h : resolve (some base) run r) : base r := by
  cases run with
  | none => exact h
  | some _ => exact h.left

def restore (saved : Policy Resource) (changes : List (Policy Resource)) : Policy Resource :=
  changes.foldl (fun prior current r => prior r ∧ current r) saved

theorem neverRevive (saved : Policy Resource) (changes : List (Policy Resource)) (r : Resource) :
    restore saved changes r ↔ saved r ∧ ∀ p ∈ changes, p r := by
  induction changes generalizing saved with
  | nil => simp [restore]
  | cons p ps ih =>
    change restore (fun x => saved x ∧ p x) ps r ↔ _
    rw [ih]
    simp [and_assoc]

/- The host converts an unlimited budget to the largest machine integer before thaw.
The two remainders are the current slice and the overdraft for later slices. -/
def clamp (fuel over cap : Nat) : Nat × Nat :=
  let first := min fuel cap
  (first, min over (cap - first))

theorem exactBudget (fuel over cap : Nat) :
    (clamp fuel over cap).1 + (clamp fuel over cap).2 = min (fuel + over) cap := by
  simp only [clamp]
  omega

end Sandbox
