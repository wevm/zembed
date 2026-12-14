/- Recovery R1 to R5. The host authorizes takeover and pays the open reservation. -/
namespace Recovery

inductive State where
  | idle | ready | reserved | released | terminal | accepted
  deriving DecidableEq

inductive Event where
  | spawn | reserve | checkpoint | finish | suspendJob | claim | takeover
  | acceptEffect | sealEffect
  deriving DecidableEq

def step : State → Event → Option State
  | .idle, .spawn => some .ready
  | .ready, .reserve => some .reserved
  | .reserved, .checkpoint => some .ready
  | .reserved, .finish => some .terminal
  | .ready, .suspendJob => some .released
  | .released, .claim => some .ready
  | .ready, .takeover => some .ready
  | .reserved, .takeover => some .ready
  | .ready, .acceptEffect => some .accepted
  | .accepted, .sealEffect => some .terminal
  | _, _ => none

theorem reserve (s : State) : step s .reserve = some .reserved ↔ s = .ready := by
  cases s <;> decide

theorem handoff (s : State) : step s .claim = some .ready ↔ s = .released := by
  cases s <;> decide

theorem takeover (s : State) :
    step s .takeover = some .ready ↔ s = .ready ∨ s = .reserved := by
  cases s <;> decide

theorem finish (s : State) : step s .finish = some .terminal ↔ s = .reserved := by
  cases s <;> decide

def applyEvent (s : State) (e : Event) := (step s e).getD s

theorem sealedReceipt (events : List Event) :
    events.foldl applyEvent .terminal = .terminal := by
  induction events with
  | nil => rfl
  | cons e _ ih => cases e <;> exact ih

theorem acceptEffect (s : State) :
    step s .acceptEffect = if s = .ready then some .accepted else none := by
  cases s <;> decide

theorem sealEffect (s : State) :
    step s .sealEffect = if s = .accepted then some .terminal else none := by
  cases s <;> decide

-- R5. No finite suffix after acceptance permits another dispatch.
theorem noSecondAccept (events : List Event) :
    step (events.foldl applyEvent .accepted) .acceptEffect = none := by
  induction events with
  | nil => rfl
  | cons e es ih =>
    cases e <;> try exact ih
    change step (es.foldl applyEvent .terminal) .acceptEffect = none
    rw [sealedReceipt]
    rfl

-- Each accepted reserve funds one checkpoint, finish or takeover, or remains open.
def balance (s : State) : Nat := if s = .reserved then 1 else 0

def charge (s : State) (e : Event) : Nat :=
  if s = .reserved ∧ (e = .checkpoint ∨ e = .finish ∨ e = .takeover) then 1 else 0

def grant (s : State) (e : Event) : Nat := if s = .ready ∧ e = .reserve then 1 else 0

def count (f : State → Event → Nat) : State → List Event → Nat
  | _, [] => 0
  | s, e :: es => f s e + count f (applyEvent s e) es

theorem conserved (s : State) (es : List Event) :
    balance s + count grant s es = count charge s es + balance (es.foldl applyEvent s) := by
  induction es generalizing s with
  | nil => simp [count]
  | cons e es ih =>
    have localStep : balance s + grant s e = charge s e + balance (applyEvent s e) := by
      cases s <;> cases e <;> decide
    simp only [count, List.foldl_cons]
    rw [← Nat.add_assoc, localStep, Nat.add_assoc, ih, Nat.add_assoc]

end Recovery
