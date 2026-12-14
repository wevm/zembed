/- The host serializes successful head changes. True means a different published tree. -/
namespace Handoff

structure Head where
  token : Nat
  revision : Nat

def advance (h : Head) (changed : Bool) : Head :=
  ⟨h.token + 1, if changed then h.revision + 1 else h.revision⟩

theorem history (steps : List Bool) (h : Head) :
    (steps.foldl advance h).token = h.token + steps.length ∧
    (steps.foldl advance h).revision = h.revision + steps.count true := by
  induction steps generalizing h with
  | nil => simp
  | cons changed rest ih =>
    rw [List.foldl_cons]
    have next := ih (advance h changed)
    cases changed <;> simp [advance] at next ⊢ <;> omega

theorem stale (steps : List Bool) (h : Head) (changed : Bool) :
    h.token < ((changed :: steps).foldl advance h).token := by
  rw [(history _ h).1, List.length_cons]
  omega

theorem review (steps : List Bool) (h : Head) :
    (steps.foldl advance h).revision = h.revision ↔ true ∉ steps := by
  rw [(history steps h).2]
  simp [List.count_eq_zero]

end Handoff
