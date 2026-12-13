/- One entry per charge across all descendants. A wait or a restore contributes no credit. -/
namespace Kernel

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

end Kernel
