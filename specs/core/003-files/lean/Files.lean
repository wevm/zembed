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

end Files
