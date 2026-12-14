/- Recovery R1 to R6. The host authorizes takeover and pays the open reservation. -/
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

-- R6. Only a complete journal supplies the receipt at the saved cursor.
def deliver (expected supplied cursor size : Nat) : Option Nat :=
  if cursor < size ∧ expected = supplied then some (cursor + 1) else none

theorem orderedDelivery (expected supplied cursor size next : Nat) :
    deliver expected supplied cursor size = some next ↔
      expected = supplied ∧ next = cursor + 1 ∧ next ≤ size := by
  unfold deliver
  split <;> simp_all <;> omega

-- Refused attempts leave the cursor unchanged. The returned list names successful deliveries.
def replay (journal : List Nat) : Nat → List Nat → List Nat
  | _, [] => []
  | cursor, call :: rest =>
    match deliver (journal[cursor]?.getD 0) call cursor journal.length with
    | none => replay journal cursor rest
    | some next => call :: replay journal next rest

theorem suffix (journal attempts : List Nat) (cursor : Nat) :
    (replay journal cursor attempts).IsPrefix (journal.drop cursor) := by
  induction attempts generalizing cursor with
  | nil => simp [replay]
  | cons call rest ih =>
    rw [replay]
    split
    · exact ih cursor
    · rename_i next h
      obtain ⟨eq, rfl, bound⟩ := (orderedDelivery _ _ _ _ _).mp h
      have valid : cursor < journal.length := bound
      rw [List.getElem?_eq_getElem valid] at eq
      rw [List.drop_eq_getElem_cons valid, ← eq]
      obtain ⟨tail, htail⟩ := ih (cursor + 1)
      exact ⟨tail, congrArg (List.cons journal[cursor]) htail⟩

end Recovery
