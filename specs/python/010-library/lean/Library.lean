/- Each primitive precharges a sequence of natural costs. A failed charge cannot enter
   the next stage. This model assumes checked or widened arithmetic before each charge. -/
def pay : Nat → List Nat → Option Nat
  | left, [] => some left
  | left, cost :: rest => if cost ≤ left then pay (left - cost) rest else none

theorem exactSpend (fuel : Nat) (costs : List Nat) :
    pay fuel costs = if costs.sum ≤ fuel then some (fuel - costs.sum) else none := by
  induction costs generalizing fuel with
  | nil => simp [pay]
  | cons cost rest ih =>
    rw [pay, ih, List.sum_cons]
    by_cases enough : cost + rest.sum ≤ fuel
    · rw [ite_eq_left (show cost ≤ fuel by omega), ite_eq_left (show rest.sum ≤ fuel - cost by omega),
          ite_eq_left enough, Nat.sub_sub]
    · rw [ite_eq_right enough]
      split
      · exact ite_eq_right (by omega)
      · rfl

theorem neverRefill (fuel previous remaining : Nat) (costs : List Nat)
    (cap : fuel ≤ previous) (ok : pay fuel costs = some remaining) :
    remaining + costs.sum ≤ previous := by
  rw [exactSpend] at ok
  split at ok
  · injection ok
    omega
  · contradiction

/- A point has two coordinates of at most ten bytes, one command and one space.
   The frame includes the style, axes and closing tags. -/
theorem svgFits (points frame : Nat) (short : frame ≤ 512)
    (admit : 512 + 24 * points ≤ 4294967295) :
    frame + (2 * 10 + 2) * points ≤ 512 + 24 * points ∧
    frame + (2 * 10 + 2) * points ≤ 4294967295 := by omega

/- For each key, projecting a permutation of the rows preserves the group total.
   Reduce modulo 2^64 to compare bit patterns for signed wrapping addition. -/
def contribution (key : String) (row : String × Int) : Int :=
  if row.1 = key then row.2 else 0

theorem groupOrder (key : String) (rows sorted : List (String × Int))
    (perm : rows.Perm sorted) :
    (rows.map (contribution key)).sum % (2^64 : Int) =
    (sorted.map (contribution key)).sum % (2^64 : Int) := by
  have equal : (rows.map (contribution key)).sum = (sorted.map (contribution key)).sum := by
    induction perm with
    | nil => rfl
    | cons _ _ ih => simp [ih]
    | swap => simp [Int.add_left_comm]
    | trans _ _ ih1 ih2 => exact ih1.trans ih2
  rw [equal]
