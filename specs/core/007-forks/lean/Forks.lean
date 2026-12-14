/- A nonempty review for one owner. The volume refuses revision overflow. -/
namespace Forks

abbrev Bytes := List UInt8
inductive Result where
  | conflict | denied | committed

def publish (base current : Nat) (rights : List Bool) (parent frozen _live : Bytes) :
    Result × Nat × Bytes :=
  if base ≠ current then (.conflict, current, parent)
  else if false ∈ rights then (.denied, current, parent)
  else (.committed, current + 1, frozen)

/- Count every intervening parent write, including a revert to identical bytes. -/
theorem stale (base : Nat) (writes : List Bytes) (changed : writes ≠ [])
    (rights : List Bool) (parent frozen live : Bytes) :
    publish base (base + writes.length) rights parent frozen live =
      (.conflict, base + writes.length, parent) := by
  have positive := List.length_pos_iff.mpr changed
  unfold publish
  exact ite_eq_left (by omega)

theorem denied (base : Nat) (rights : List Bool) (missing : false ∈ rights)
    (parent frozen live : Bytes) :
    publish base base rights parent frozen live = (.denied, base, parent) := by
  simp [publish, missing]

theorem reviewed (base : Nat) (rights : List Bool) (allowed : false ∉ rights)
    (parent frozen live : Bytes) :
    publish base base rights parent frozen live = (.committed, base + 1, frozen) := by
  simp [publish, allowed]

end Forks
