/- Natural numbers describe offsets before conversion to a bounded host index. -/
namespace Files

def fits (size offset length : Nat) : Prop := offset ≤ size ∧ length ≤ size - offset

theorem range (size offset length : Nat) :
    fits size offset length ↔ offset + length ≤ size := by
  unfold fits
  omega

def address (offset : Nat) : Nat × Nat := (offset / 4096, offset % 4096)

theorem roundTrip (offset : Nat) :
    (address offset).2 < 4096 ∧ (address offset).1 * 4096 + (address offset).2 = offset := by
  simp only [address]
  omega

theorem unique (a b : Nat) (h : address a = address b) : a = b := by
  have ha := (roundTrip a).2
  rw [h, (roundTrip b).2] at ha
  exact ha.symm

/- Drop later blocks and clear just the unused part of the boundary block. A missing
block reads as zero when the file grows again. -/
def truncate (blocks : Nat × Nat → UInt8) (cut : Nat) (key : Nat × Nat) : UInt8 :=
  let boundary := address cut
  if key.1 < boundary.1 ∨ (key.1 = boundary.1 ∧ key.2 < boundary.2) then blocks key
  else 0

theorem regrow (blocks : Nat × Nat → UInt8) (cut pos : Nat) :
    truncate blocks cut (address pos) = if pos < cut then blocks (address pos) else 0 := by
  have before : (pos / 4096 < cut / 4096 ∨
      (pos / 4096 = cut / 4096 ∧ pos % 4096 < cut % 4096)) ↔ pos < cut := by omega
  simp only [truncate, address, before]

/- Descriptors resolve to open IDs. Only the open ID owns a cursor. -/
structure Read where
  start : Nat
  count : Nat
  cursors : Nat → Nat

def read (opens cursors : Nat → Nat) (fd size length : Nat) (offset : Option Nat) : Read :=
  let id := opens fd
  let start := offset.getD (cursors id)
  let count := min length (size - start)
  let next := fun key => if key = id then start + count else cursors key
  ⟨start, count, if offset.isSome then cursors else next⟩

theorem shared (opens cursors : Nat → Nat) (fd alias size length : Nat)
    (same : opens alias = opens fd) :
    let result := read opens cursors fd size length none
    let old := cursors (opens alias)
    result.start = old ∧ result.count = min length (size - old) ∧
      result.cursors (opens alias) = old + result.count := by
  simp [read, same]

theorem independent (opens cursors : Nat → Nat) (fd other size length : Nat)
    (different : opens other ≠ opens fd) :
    (read opens cursors fd size length none).cursors (opens other) = cursors (opens other) := by
  simp [read, different]

theorem positional (opens cursors : Nat → Nat) (fd size length pos : Nat) :
    read opens cursors fd size length (some pos) = ⟨pos, min length (size - pos), cursors⟩ := by
  rfl

/- Each checked hunk transforms a private root or refuses it. The root includes every file.
The relation requires a successful transition for every hunk, in order. -/
variable {Root : Type}
abbrev Hunk (Root : Type) := Root → Option Root

inductive Applied : Root → List (Hunk Root) → Root → Prop where
  | nil : Applied root [] root
  | cons : hunk root = some next → Applied next rest final → Applied root (hunk :: rest) final

def stage (root : Root) (patch : List (Hunk Root)) : Option Root :=
  patch.foldl (fun draft hunk => draft.bind hunk) (some root)

theorem staged (root final : Root) (patch : List (Hunk Root)) :
    stage root patch = some final ↔ Applied root patch final := by
  constructor
  · induction patch generalizing root with
    | nil => intro h; cases h; exact .nil
    | cons hunk rest ih =>
      simp only [stage, List.foldl_cons, Option.bind_some]
      cases h : hunk root with
      | some next => exact fun ok => .cons h (ih next ok)
      | none =>
        have failed : ∀ tail : List (Hunk Root),
            tail.foldl (fun draft step => draft.bind step) none = none := by
          intro tail
          induction tail with
          | nil => rfl
          | cons _ _ ih => exact ih
        simp [failed]
  · intro applied
    induction applied with
    | nil => rfl
    | cons h _ ih => simp only [stage, List.foldl_cons, Option.bind_some, h]; exact ih

def publish (root : Root) (revision expected : Nat) (patch : List (Hunk Root)) : Root × Nat :=
  match stage root patch with
  | some final => if revision = expected then (final, revision + 1) else (root, revision)
  | none => (root, revision)

theorem allOrNone (root : Root) (revision expected : Nat) (patch : List (Hunk Root)) :
    let result := publish root revision expected patch
    (revision = expected ∧ Applied root patch result.1 ∧ result.2 = revision + 1) ∨
    ((revision ≠ expected ∨ ¬ ∃ final, Applied root patch final) ∧ result = (root, revision)) := by
  cases h : stage root patch <;> by_cases eq : revision = expected <;>
    simp [publish, ← staged, h, eq]

end Files
