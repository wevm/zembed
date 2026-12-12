/-
The fuel of a sliced run equals the fuel of an unsliced one, for every program, budget, and
slice. `Cellrun.tla` model-checks the run protocol with budgets up to 4. This file proves the
fuel claim it rests on with no bound, in core Lean with no library.

A program is the steps the engine takes. An instruction that polls costs one unit and can stop
before it runs (`src/run.zig`). A regular expression match costs `k` units and cannot stop
midway, so it may spend the overdraft past the slice's fuel (`src/strings.zig`). The
unsliced run holds the whole budget as fuel. The sliced run holds `fuel` and `over`, and when a
poll finds no fuel with overdraft left, it pauses and takes the next slice (`src/cell/cellrun.zig`
`refuel`).
-/

inductive Step where
  | instr
  | regex (k : Nat)

/-- How a run ends: done with the budget it left, or failed with `n` steps not yet run. -/
inductive Res where
  | done (left : Nat)
  | failed (n : Nat)
  deriving DecidableEq

/-- The run with the whole budget as fuel, as an unsliced cell runs. -/
def unsliced : Nat → List Step → Res
  | f, [] => .done f
  | f, .instr :: ps => if f = 0 then .failed (ps.length + 1) else unsliced (f - 1) ps
  | f, .regex k :: ps => if f < k then .failed (ps.length + 1) else unsliced (f - k) ps

/-- `refuel` in `src/cell/cellrun.zig`: one slice of the budget left, and the rest as the
overdraft. -/
def refuel (s left : Nat) : Nat × Nat := (Nat.min s left, left - Nat.min s left)

/-- The run in slices of `s`: `fuel` now and `over` that only a match spends past it. A poll
with no fuel pauses and refuels while overdraft is left, and fails once none is. -/
def sliced (s : Nat) (hs : 0 < s) : Nat → Nat → List Step → Res
  | fuel, over, [] => .done (fuel + over)
  | fuel, over, .instr :: ps =>
    if fuel = 0 then
      if over = 0 then .failed (ps.length + 1)
      else sliced s hs (refuel s over).1 (refuel s over).2 (.instr :: ps)
    else sliced s hs (fuel - 1) over ps
  | fuel, over, .regex k :: ps =>
    if fuel + over < k then .failed (ps.length + 1)
    else sliced s hs (fuel - k) (over - (k - fuel)) ps
termination_by _ over ps => (ps.length, over)
decreasing_by
  all_goals simp_wf
  · -- A pause takes at least one unit of the overdraft into the slice.
    right
    simp [refuel, Nat.min_def]
    split <;> omega
  all_goals (left; simp)

/-- C1, C2: a slice holds at most `s`, the two parts make the budget left, and a slice of a
nonempty budget holds at least one unit, so a pause always makes progress. -/
theorem refuel_bounds (s left : Nat) (hs : 0 < s) :
    (refuel s left).1 ≤ s ∧ (refuel s left).1 + (refuel s left).2 = left ∧
      (0 < left → 0 < (refuel s left).1) := by
  simp [refuel, Nat.min_def]
  split <;> omega

/-- The sliced run ends as the unsliced run with its fuel and overdraft as the budget, for
every split of the budget into the two. -/
theorem sliced_eq (s : Nat) (hs : 0 < s) :
    ∀ (n over fuel : Nat) (ps : List Step), ps.length + over ≤ n →
      sliced s hs fuel over ps = unsliced (fuel + over) ps := by
  intro n
  induction n with
  | zero =>
    intro over fuel ps h
    have hp : ps = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst hp
    simp [sliced, unsliced]
  | succ n ih =>
    intro over fuel ps h
    match ps with
    | [] => simp [sliced, unsliced]
    | .instr :: ps =>
      simp only [List.length_cons] at h
      by_cases hf : fuel = 0
      · by_cases ho : over = 0
        · subst hf; subst ho; simp [sliced, unsliced]
        · have hb := refuel_bounds s over hs
          rw [sliced, ite_eq_left hf, ite_eq_right ho]
          rw [ih _ _ _ (by simp only [List.length_cons]; omega)]
          rw [hb.2.1, hf, Nat.zero_add]
      · rw [sliced, ite_eq_right hf, ih _ _ _ (by omega)]
        simp only [unsliced]
        rw [ite_eq_right (by omega)]
        congr 1
        omega
    | .regex k :: ps =>
      simp only [List.length_cons] at h
      by_cases hk : fuel + over < k
      · rw [sliced, ite_eq_left hk]
        simp [unsliced, hk]
      · rw [sliced, ite_eq_right hk, ih _ _ _ (by omega)]
        simp only [unsliced]
        rw [ite_eq_right hk]
        congr 1
        omega

/-- The theorem the cell relies on: a cell in slices of `s` ends exactly as an unsliced cell
with the same budget, done with the same budget left or failed at the same step. -/
theorem sliced_matches_unsliced (s budget : Nat) (hs : 0 < s) (ps : List Step) :
    sliced s hs (refuel s budget).1 (refuel s budget).2 ps = unsliced budget ps := by
  rw [sliced_eq s hs (ps.length + (refuel s budget).2) _ _ ps (Nat.le_refl _)]
  rw [(refuel_bounds s budget hs).2.1]

/-! The executable model. `lean --run Fuel.lean CASES` reads one case per line, a slice, a
budget, and the steps (`i` for an instruction, a number `k` for a match of `k` units), and
prints how the unsliced run and the sliced run end, as `d<left>` or `f<n>`, or `-` for the
sliced run of a zero slice. `tests/labs/fuel_lab.zig` compares the Zig core with these
answers, the way AWS checks Cedar's Rust against its Lean model. -/

def parseStep (t : String) : Step := if t == "i" then .instr else .regex t.toNat!

def render : Res → String
  | .done left => s!"d{left}"
  | .failed n => s!"f{n}"

def answer (line : String) : String :=
  match (line.splitOn " ").filter (· ≠ "") with
  | sText :: bText :: rest =>
    let s := sText.toNat!
    let budget := bText.toNat!
    let ps := rest.map parseStep
    let u := render (unsliced budget ps)
    if hs : 0 < s then
      s!"{u} {render (sliced s hs (refuel s budget).1 (refuel s budget).2 ps)}"
    else s!"{u} -"
  | _ => "?"

def main (args : List String) : IO Unit := do
  match args with
  | [path] =>
    let out ← IO.getStdout
    for line in (← IO.FS.lines path) do
      out.putStrLn (answer line)
  | _ => throw (IO.userError "usage: lean --run Fuel.lean CASES")
