/-
Unbounded safety of live mount operations in core Lean. The model assumes the worker
checks identity, epoch and exact journal keys before it acts. It makes no progress claim.

Run from the repository root with Lean 4.36.0 on PATH:

    dir=specs/core/008-mounts/lean
    check=specs/javascript/018-cells/lean/proofs_check.sh
    lean "$dir/Mounts.lean"
    zig run tools/mutate.zig -- "$dir/proofs.mutations.json" --clean "$check" lean
    for i in 0 1 2 3; do
      zig run tools/mutate.zig -- "$dir/proofs.mutations.json" --index "$i" "$check" lean || exit 1
    done
-/

namespace Mounts

abbrev Bytes := List UInt8

/-- M6 and M8. Each peer chunk changes the revision between lookup and publication.
After a definite refusal the worker reads again. Only a stable lookup permits a commit. -/
def retry (body : Bytes) (observed : Bytes) : List Bytes → Bytes
  | [] => observed ++ body
  | peer :: rest => retry body (observed ++ peer) rest

/-- Any finite sequence of peer appends precedes the successful append, in order. -/
theorem retry_preserves_peers (body base : Bytes) (peers : List Bytes) :
    retry body base peers = base ++ peers.flatten ++ body := by
  induction peers generalizing base with
  | nil => simp [retry]
  | cons peer rest ih => simp [retry, ih, List.append_assoc]

/-- M9. A fresh create returns the bytes to publish or none on conflict. -/
def create (body : Bytes) (live : Option Bytes) (observed current : Nat) : Option Bytes :=
  if observed = current then
    match live with
    | none => some body
    | some _ => none
  else none

/-- Even an empty file prevents publication at any revision. -/
theorem create_exclusive (body : Bytes) (live : Option Bytes) (observed current : Nat) :
    create body live observed current = some body ↔ live = none ∧ observed = current := by
  by_cases h : observed = current
  · cases live <;> simp [create, h]
  · simp [create, h]

/-- One exact saved reply per confirmed effect, in dispatch order. No fresh effects enter
this list. Each replay returns the saved bytes and revision, not the live file. -/
structure Reply where
  bytes : Bytes
  revision : Nat

def replay (live : Bytes) : List Reply → Bytes × List Reply
  | [] => (live, [])
  | saved :: rest =>
    let next := replay live rest
    (next.1, saved :: next.2)

/-- M5. Stop at any cut in the confirmed prefix, even after peers change the file. -/
theorem replay_prefix (live : Bytes) (confirmed : List Reply) (cut : Nat) :
    replay live (confirmed.take cut) = (live, confirmed.take cut) := by
  induction confirmed generalizing cut with
  | nil => simp [replay]
  | cons saved rest ih => cases cut <;> simp [replay, ih]

structure Grants where
  read : Bool
  write : Bool
  cap : Nat

/-- Successful branch of Grants.narrow in src/sdk/mount.zig. -/
def narrow (parent child : Grants) : Option Grants :=
  if (child.read → parent.read) ∧ (child.write → parent.write) ∧
      0 < child.cap ∧ child.cap ≤ parent.cap then some child else none

def descend (parent : Grants) : List Grants → Option Grants
  | [] => some parent
  | child :: rest => (narrow parent child).bind fun g => descend g rest

/-- Any accepted chain preserves both rights restrictions and the ancestor's byte cap. -/
theorem no_widening (root leaf : Grants) (path : List Grants)
    (accepted : descend root path = some leaf) :
    (leaf.read → root.read) ∧ (leaf.write → root.write) ∧ leaf.cap ≤ root.cap := by
  induction path generalizing root with
  | nil =>
    simp [descend] at accepted
    subst leaf
    simp
  | cons child rest ih =>
    simp only [descend, narrow] at accepted
    split at accepted
    · rename_i h
      obtain ⟨r, w, cap⟩ := ih child accepted
      exact ⟨fun a => h.1 (r a), fun a => h.2.1 (w a), Nat.le_trans cap h.2.2.2⟩
    · contradiction

end Mounts
