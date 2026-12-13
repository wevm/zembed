/- A binding identifies the tenant, workspace and mount together. A revision never repeats
within that binding. The provider must authenticate both facts. -/
namespace Volume

structure Version where
  binding : Nat
  revision : Nat
  deriving DecidableEq

abbrev Bytes := List UInt8
structure View where
  version : Version
  data : Bytes

def commit (now : View) (base : Version) (data : Bytes) : Option View :=
  if base = now.version then
    some ⟨{ now.version with revision := now.version.revision + 1 }, data⟩
  else none

theorem onlyOriginal (now : View) (base : Version) (data : Bytes) :
    (commit now base data).isSome = true ↔
      base.binding = now.version.binding ∧ base.revision = now.version.revision := by
  cases base
  cases now with
  | mk version _ => cases version; simp [commit]

/- An append can refresh the observation only after a definite refusal. A missing
acknowledgment is not a refusal and never enters this transition. -/
def append (held now : View) (suffix : Bytes) : Option View :=
  if held.version.binding ≠ now.version.binding then none else
  match commit now held.version (held.data ++ suffix) with
  | some next => some next
  | none => commit now now.version (now.data ++ suffix)

theorem foreign (held now : View) (suffix : Bytes)
    (h : held.version.binding ≠ now.version.binding) : append held now suffix = none := by
  simp [append, h]

theorem preservesPeer (held now : View) (suffix : Bytes)
    (paired : held.version = now.version → held.data = now.data)
    (same : held.version.binding = now.version.binding) :
    append held now suffix = some ⟨⟨held.version.binding, now.version.revision + 1⟩,
      now.data ++ suffix⟩ := by
  by_cases h : held.version = now.version
  · simp [append, commit, h, paired h]
  · simp [append, commit, h, same]

end Volume
