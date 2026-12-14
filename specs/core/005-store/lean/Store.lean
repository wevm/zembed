/- The log records winners in commit order. Its length represents the current token.
   The store retains witnesses from floor onward. Compare exact bytes, abstracting the hash. -/
namespace Store

abbrev Bytes := List UInt8

inductive Exchange where
  | stored (token : Nat)
  | replayed
  | conflict
  | uncertain

def exchange (log : List Bytes) (floor parent : Nat) (value : Bytes) : Exchange :=
  if parent = log.length then .stored (parent + 1)
  else if parent < floor then .uncertain
  else match log[parent]? with
    | none => .uncertain
    | some winner => if value = winner then .replayed else .conflict

theorem fresh (log : List Bytes) (floor parent next : Nat) (value : Bytes) :
    exchange log floor parent value = .stored next ↔
      parent = log.length ∧ next = parent + 1 := by
  unfold exchange
  split
  · simp_all [eq_comm]
  · split <;> cases log[parent]? <;> simp_all <;> split <;> simp

/- A recreated database can reuse a numeric token. Compare its predecessor under the lock. -/
def guarded (log : List Bytes) (floor parent : Nat) (prior : Option Bytes) (value : Bytes) : Exchange :=
  if parent = log.length ∧ prior ≠ log.getLast? then .conflict
  else exchange log floor parent value

theorem guardedFresh (log : List Bytes) (floor parent next : Nat) (prior : Option Bytes)
    (value : Bytes) :
    guarded log floor parent prior value = .stored next ↔
      parent = log.length ∧ prior = log.getLast? ∧ next = parent + 1 := by
  unfold guarded
  split
  · simp_all
  · rw [fresh]
    grind

theorem original (earlier later : List Bytes) (winner value : Bytes) (floor : Nat) :
    exchange (earlier ++ winner :: later) floor earlier.length value =
      if earlier.length < floor then .uncertain
      else if value = winner then .replayed else .conflict := by
  have h : earlier.length ≠ (earlier ++ winner :: later).length := by simp
  unfold exchange
  rw [ite_eq_right h, List.getElem?_append_right (Nat.le_refl earlier.length)]
  simp

/- No function of the current token and body can classify even a fixed retry at token 1. -/
theorem insufficient (answer : Nat → Bytes → Exchange) (p q r : Bytes) (diff : p ≠ q) :
    ¬ ∀ winner, answer 3 r = exchange [[], winner, r] 0 1 p := by
  intro correct
  have same := (correct p).symm.trans (correct q)
  simp [exchange, diff] at same

end Store
