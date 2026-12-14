/- Recovery R1 to R7. The host authorizes takeover and pays the open reservation. -/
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

-- R7. Files refines the ordinary reservation protocol at the pending request boundary.
-- Assume fresh publication, sufficient fuel and valid frames. A match includes the
-- binding and, for approval, the operation, path and data besides the request ID.
namespace Files

inductive Phase where
  | ready (last : Nat) | reserved (last : Nat)
  | pending (id : Nat) | approved (id : Nat)
  | terminal | uncertain
  deriving DecidableEq

-- Settlement resumes instructions. Only a subsequent instruction can raise a fresh request.
inductive Reply where
  | resume | finish | uncertain

def consume (id : Nat) : Reply → Phase
  | .resume => .ready id
  | .finish => .terminal
  | .uncertain => .uncertain

inductive Action where
  | reserve | takeover
  | advance (request : Bool)
  | approve (id : Nat) (exactRequest : Bool)
  | settle (id : Nat) (bound : Bool) (reply : Reply)

inductive Decision where
  | refuse | publish | dispatch (id : Nat) | settled (id : Nat)

structure Plan where
  phase : Phase
  paid : Nat
  decision : Decision

def run (p : Phase) (paid : Nat) (a : Action) : Plan :=
  match p, a with
  | .ready last, .reserve => ⟨.reserved last, paid + 1, .publish⟩
  | .reserved last, .advance request =>
    ⟨if request then .pending (last + 1) else .ready last, paid, .publish⟩
  | .pending id, .approve supplied exactRequest =>
    if supplied = id ∧ exactRequest then ⟨.approved id, paid + 1, .dispatch id⟩
    else ⟨p, paid, .refuse⟩
  | .approved id, .settle supplied bound reply =>
    if supplied = id ∧ bound then ⟨consume id reply, paid, .settled id⟩
    else ⟨p, paid, .refuse⟩
  | .approved id, .takeover => ⟨consume id .uncertain, paid, .publish⟩
  | .reserved last, .takeover => ⟨.ready last, paid, .publish⟩
  | .ready _, .takeover | .pending _, .takeover => ⟨p, paid, .publish⟩
  | _, _ => ⟨p, paid, .refuse⟩

theorem dispatchOnly (p : Phase) (paid id : Nat) (a : Action) :
    (run p paid a).decision = .dispatch id ↔ p = .pending id ∧ a = .approve id true := by
  cases p <;> cases a <;> simp [run] <;> split <;> simp_all <;> grind

theorem chargeOnce (p : Phase) (paid id : Nat) (exactRequest : Bool) :
    run p paid (.approve id exactRequest) =
      if p = .pending id ∧ exactRequest then ⟨.approved id, paid + 1, .dispatch id⟩
      else ⟨p, paid, .refuse⟩ := by
  cases p <;> simp [run] <;> split <;> simp_all [eq_comm]

theorem settlementOnly (p : Phase) (paid id : Nat) (bound : Bool) (reply : Reply) :
    run p paid (.settle id bound reply) =
      if p = .approved id ∧ bound = true then ⟨consume id reply, paid, .settled id⟩
      else ⟨p, paid, .refuse⟩ := by
  cases p <;> simp [run] <;> split <;> simp_all [eq_comm]

-- After settlement, every remaining request has a larger ID, even after another approval.
def past (id : Nat) : Phase → Prop
  | .pending next | .approved next => id < next
  | .ready last | .reserved last => id ≤ last
  | _ => True

theorem staysPast (id : Nat) (s : Plan) (a : Action) (h : past id s.phase) :
    past id (run s.phase s.paid a).phase := by
  obtain ⟨p, paid, d⟩ := s
  cases p <;> cases a <;> simp only [run] <;> try split
  all_goals simp_all [past, consume]
  all_goals try omega
  rename_i reply _
  cases reply <;> simp <;> omega

theorem continues (id paid : Nat) :
    let resumed := run (.approved id) paid (.settle id true .resume)
    let reserved := run resumed.phase resumed.paid .reserve
    run reserved.phase reserved.paid (.advance true) = ⟨.pending (id + 1), paid + 1, .publish⟩ := by
  simp [run, consume]

theorem consumesOnce (paid id : Nat) (reply retry : Reply) (actions : List Action) :
    let next := actions.foldl (fun s a => run s.phase s.paid a)
      (run (.approved id) paid (.settle id true reply))
    run next.phase next.paid (.settle id true retry) = ⟨next.phase, next.paid, .refuse⟩ ∧
    run next.phase next.paid (.approve id true) = ⟨next.phase, next.paid, .refuse⟩ := by
  have keeps (s : Plan) (h : past id s.phase) :
      past id (actions.foldl (fun t a => run t.phase t.paid a) s).phase := by
    induction actions generalizing s with
    | nil => exact h
    | cons a _ ih => exact ih _ (staysPast id s a h)
  have h := keeps (run (.approved id) paid (.settle id true reply)) (by
    cases reply <;> simp [run, consume, past] <;> omega)
  dsimp only
  rw [settlementOnly, chargeOnce]
  split <;> split <;> simp_all [past]

-- Until consumption the ID stays approved, even across refusals and repeated attempts.
theorem dispatchOnce (paid id : Nat) (actions : List Action) (attempt : Action) :
    let next := actions.foldl (fun s a => run s.phase s.paid a)
      (run (.pending id) paid (.approve id true))
    (run next.phase next.paid attempt).decision ≠ .dispatch id := by
  have keeps (s : Plan) (h : s.phase = .approved id ∨ past id s.phase) :
      let next := actions.foldl (fun t a => run t.phase t.paid a) s
      next.phase = .approved id ∨ past id next.phase := by
    induction actions generalizing s with
    | nil => exact h
    | cons a _ ih =>
      apply ih
      rcases h with h | h
      · simp only [h]
        cases a with
        | settle _ _ reply => cases reply <;> simp [run] <;> split <;> simp [consume, past]
        | _ => simp [run, consume, past]
      · exact Or.inr (staysPast id s a h)
  have h := keeps (run (.pending id) paid (.approve id true)) (by simp [run])
  dsimp only at h ⊢
  rw [Ne, dispatchOnly]
  rintro ⟨eq, _⟩
  simp [eq, past] at h

theorem lostReply (paid id : Nat) :
    run (.approved id) paid .takeover = ⟨.uncertain, paid, .publish⟩ := rfl

theorem sealedUncertainty (paid : Nat) (a : Action) :
    run .uncertain paid a = ⟨.uncertain, paid, .refuse⟩ := by
  cases a <;> rfl

theorem lostInstruction (paid last : Nat) :
    let reserved := run (.ready last) paid .reserve
    run reserved.phase reserved.paid .takeover = ⟨.ready last, paid + 1, .publish⟩ := rfl

theorem ordinaryTakeover (paid id : Nat) :
    run (.reserved id) paid .takeover = ⟨.ready id, paid, .publish⟩ ∧
    run (.ready id) paid .takeover = ⟨.ready id, paid, .publish⟩ ∧
    run (.pending id) paid .takeover = ⟨.pending id, paid, .publish⟩ := by
  exact ⟨rfl, rfl, rfl⟩

-- Erase the request and failure detail to recover the shared job phase.
def job : Phase → State
  | .ready _ | .pending _ => .ready
  | .reserved _ | .approved _ => .reserved
  | .terminal | .uncertain => .terminal

def transition (a : Action) (next : Phase) : Event :=
  match a with
  | .reserve | .approve .. => .reserve
  | .advance _ => .checkpoint
  | .settle .. => if job next = .terminal then .finish else .checkpoint
  | .takeover => if job next = .terminal then .finish else .takeover

theorem refinesStep (p : Phase) (paid : Nat) (a : Action) :
    let next := run p paid a
    (next.decision = .refuse → next.phase = p ∧ next.paid = paid) ∧
    (next.decision ≠ .refuse →
      step (job p) (transition a next.phase) = some (job next.phase)) := by
  cases a
  case' advance request => cases request
  case' settle _ _ reply => cases reply
  all_goals cases p <;> simp only [run] <;> try split
  all_goals simp [transition, job, step, consume]

end Files
end Recovery
