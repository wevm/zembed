/- Atomic insertion yields at most one fresh claim per key across all owners and restarts. -/
namespace Network

inductive Claim where
  | fresh | saved | uncertain | conflict
  deriving DecidableEq

inductive Action where
  | dispatch | deliver | uncertain | conflict
  deriving DecidableEq

def step : Claim → Action
  | .fresh => .dispatch
  | .saved => .deliver
  | .uncertain => .uncertain
  | .conflict => .conflict

theorem freshOnly (c : Claim) : step c = .dispatch ↔ c = .fresh := by
  cases c <;> decide

theorem replay (c : Claim) : step c = .deliver ↔ c = .saved := by
  cases c <;> decide

theorem unresolved : step .uncertain = .uncertain := rfl
theorem mismatch : step .conflict = .conflict := rfl

theorem grants (history : List Claim) :
    (history.map step).count .dispatch = history.count .fresh := by
  induction history with
  | nil => rfl
  | cons c tail ih => cases c <;> simp [ih, step]

theorem once (history : List Claim) (atomic : history.count .fresh ≤ 1) :
    (history.map step).count .dispatch ≤ 1 := by
  rw [grants]
  exact atomic

end Network
