/- One entry per charge across all descendants. A wait or a restore contributes no credit. -/
namespace Execution

def debit (balance : Option Nat) (cost : Nat) : Option Nat := do
  let left ← balance
  if cost ≤ left then some (left - cost) else none

theorem shared (costs : List Nat) (budget : Nat) :
    costs.foldl debit (some budget) =
      if costs.sum ≤ budget then some (budget - costs.sum) else none := by
  have exhausted (xs : List Nat) : xs.foldl debit none = none := by
    induction xs with
    | nil => rfl
    | cons _ _ ih => exact ih
  induction costs generalizing budget with
  | nil => simp
  | cons cost rest ih =>
    rw [List.foldl_cons, List.sum_cons]
    have step : debit (some budget) cost =
        if cost ≤ budget then some (budget - cost) else none := rfl
    rw [step]
    split
    · rw [ih]
      split <;> split <;> first | rfl | (congr 1 <;> omega) | omega
    · rw [exhausted, ite_eq_right (by omega)]

/- A wait contributes zero bytes. Only an acknowledgment advances the writer. -/
def advance (pending : List UInt8) (count : Nat) : List UInt8 := pending.drop count

theorem suffix (counts : List Nat) (input : List UInt8) (valid : counts.sum ≤ input.length) :
    let pending := counts.foldl advance input
    input.take counts.sum ++ pending = input ∧ pending.length + counts.sum = input.length := by
  have rest (xs : List Nat) (bs : List UInt8) : xs.foldl advance bs = bs.drop xs.sum := by
    induction xs generalizing bs with
    | nil => simp
    | cons n tail ih => rw [List.foldl_cons, ih, advance, List.drop_drop, List.sum_cons]
  dsimp
  rw [rest, List.take_append_drop, List.length_drop, Nat.sub_add_cancel valid]
  exact ⟨rfl, rfl⟩

end Execution
