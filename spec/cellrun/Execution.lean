/- Register lowering in src/peephole.zig and src/run.zig. The operator supplies JavaScript
semantics. The proof concerns operand order, exceptions, conversion operands, destination
aliasing, and the surrounding stack. No branch may enter a fused instruction halfway. -/
namespace Register

inductive Value where
  | number (n : Int)
  | other (id : Nat)
  | hole

structure State where
  slots : Nat → Value
  stack : List Value

inductive Result where
  | next (s : State)
  | uninitialized (slot : Nat)
  | convert (s : State)

abbrev Operator := Int → Int → Value

def load (s : State) (i : Nat) (k : State → Result) : Result :=
  match s.slots i with
  | .hole => .uninitialized i
  | v => k { s with stack := v :: s.stack }

def store (s : State) (dst : Option Nat) : Result :=
  match dst, s.stack with
  | some d, v :: tail => .next ⟨fun i => if i = d then v else s.slots i, tail⟩
  | _, _ => .next s

def stackOp (op : Operator) (dst : Option Nat) (s : State) : Result :=
  match s.stack with
  | .number y :: .number x :: tail => store { s with stack := op x y :: tail } dst
  | _ => .convert s

def fused (op : Operator) (s : State) (a b : Nat) (dst : Option Nat) : Result :=
  match s.slots a, s.slots b with
  | .hole, _ => .uninitialized a
  | _, .hole => .uninitialized b
  | .number x, .number y =>
    match dst with
    | some d => .next { s with slots := fun i => if i = d then op x y else s.slots i }
    | none => .next { s with stack := op x y :: s.stack }
  | x, y => .convert { s with stack := y :: x :: s.stack }

/-- Any binary operator, including noncommutative ones. A conversion gets the original stack. -/
theorem lower (op : Operator) (s : State) (a b : Nat) (dst : Option Nat) :
    fused op s a b dst = load s a (fun t => load t b (stackOp op dst)) := by
  cases ha : s.slots a <;> cases hb : s.slots b <;> cases dst <;>
    simp [fused, load, stackOp, store, ha, hb]

structure Instruction where
  op : Operator
  a : Nat
  b : Nat
  dst : Option Nat

def execute (step : Instruction → State → Result) : List Instruction → Result → Result
  | [], r => r
  | i :: rest, .next s => execute step rest (step i s)
  | _ :: _, r => r

def portable (i : Instruction) (s : State) : Result :=
  load s i.a (fun t => load t i.b (stackOp i.op i.dst))

def register (i : Instruction) (s : State) : Result := fused i.op s i.a i.b i.dst

/-- At every instruction boundary the portable continuation can take over. An exception or
conversion stops both paths before any later write. The host must restore the same state. -/
theorem resume (before after : List Instruction) (r : Result) :
    execute portable after (execute register before r) = execute portable (before ++ after) r := by
  induction before generalizing r with
  | nil => rfl
  | cons i rest ih =>
    cases r with
    | next s => simp only [List.cons_append, execute, ih, register, portable, lower]
    | uninitialized n => cases after <;> rfl
    | convert s => cases after <;> rfl

/-- Complete loop iterations cost the same as separate polls. The next partially funded
iteration stays in ordinary dispatch, including when the budget ends at a back edge. -/
def poll (cost : Nat) : Nat → Nat → Nat × Nat
  | 0, fuel => (0, fuel)
  | n + 1, fuel =>
    if fuel < cost then (0, fuel) else
      let r := poll cost n (fuel - cost)
      (r.1 + 1, r.2)

theorem batch (cost : Nat) (positive : cost > 0) (n fuel : Nat) :
    let count := min n (fuel / cost)
    poll cost n fuel = (count, fuel - count * cost) := by
  induction n generalizing fuel with
  | zero => simp [poll]
  | succ n ih =>
    by_cases h : fuel < cost
    · simp [poll, h, Nat.div_eq_of_lt h]
    · have hdiv : fuel / cost = (fuel - cost) / cost + 1 :=
        Nat.div_eq_sub_div positive (Nat.le_of_not_gt h)
      simp only [poll, ite_eq_right h, ih, hdiv, Nat.succ_min_succ, Nat.succ_mul]
      congr 1
      omega

end Register

/- A successful guard admits a pure iteration. It reads the live registers and overwrites
all virtual outputs before use. A failed guard or a partial slice ends the accepted prefix.
This law does not establish that the Zig decoder selected a pure path. -/
namespace Trace

variable {R V : Type} (step : R → R × V) (cost : Nat)

structure State (R V : Type) where
  regs : R
  material : V
  fuel : Nat

def ordinary (s : State R V) : State R V :=
  let p := step s.regs
  ⟨p.1, p.2, s.fuel - cost⟩

def run : Nat → State R V → State R V
  | 0, s => s
  | n + 1, s => run n (ordinary step cost s)

def delayed : Nat → State R V → State R V
  | 0, s => s
  | 1, s => ordinary step cost s
  | n + 2, s => delayed (n + 1) ⟨(step s.regs).1, s.material, s.fuel - cost⟩

/-- One final ordinary iteration suffices for any incoming material and any continuation.
The prefix length includes this last iteration. The host can snapshot its result. -/
theorem exit (n : Nat) (s : State R V) (resume : State R V → State R V) :
    resume (delayed step cost n s) = resume (run step cost n s) := by
  cases n with
  | zero => rfl
  | succ n =>
    suffices h : ∀ (x : State R V) (v : V), delayed step cost (n+1) { x with material := v } =
        run step cost (n+1) x from congrArg resume (h s s.material)
    induction n with
    | zero => intros; rfl
    | succ n ih =>
      intro x v
      exact ih (ordinary step cost x) v

/-- A generator round charges both sides, including the method call. -/
theorem exchange (fuel producer consumer : Nat) :
    fuel - (producer + consumer + 1) = fuel - producer - consumer - 1 := by omega

end Trace

/- src/promise.zig stores handler stack positions relative to the suspended frame, never
relative to the caller that happened to resume it. Addresses model checked in-bounds indices.
The slot list includes expression temporaries but excludes the value sent to the caller. -/
namespace Activation

structure Handler where
  kind : Nat
  pc : Nat
  sp : Nat

structure Frame where
  pc : Nat
  slots : List Register.Value
  handlers : List Handler

def save (base : Nat) (f : Frame) : Frame :=
  { f with handlers := f.handlers.map fun h => { h with sp := h.sp - base } }

def restore (base : Nat) (a : Frame) : Frame :=
  { a with handlers := a.handlers.map fun h => { h with sp := base + h.sp } }

/-- A saved activation may move between callers of arbitrary depths. Repeated moves cannot
accumulate a displacement, change handler order or drop a register. -/
theorem move (a : Frame) (oldBase newBase : Nat) :
    restore newBase (save oldBase (restore oldBase a)) = restore newBase a := by
  have undo : save oldBase (restore oldBase a) = a := by
    simp [save, restore, List.map_map, Function.comp_def]
  rw [undo]

/-- The first save starts with absolute positions. Only handlers belonging to this frame
can move. Subtraction would lose information for a handler below the frame base. -/
theorem first (f : Frame) (base : Nat) (owned : ∀ h ∈ f.handlers, base ≤ h.sp) :
    restore base (save base f) = f := by
  have eq : (f.handlers.map fun h => { h with sp := base + (h.sp - base) }) = f.handlers := by
    refine Eq.trans (List.map_congr_left ?_) (List.map_id _)
    intro h hm
    simp [Nat.add_sub_of_le (owned h hm)]
  simp only [restore, save, List.map_map, Function.comp_def, eq]

end Activation

/- src/run.zig closes an iterator by calling its return method above the live window.
The callee can overwrite all its own registers. Its result goes nowhere. The suspended
instruction must still read its completion at the same offset, even inside a finally. -/
namespace Window

abbrev File := Nat → Register.Value

def enterClose (caller callee : File) (limit : Nat) : File :=
  fun i => if i < limit then caller i else callee (i - limit)

def closeAll (caller : File) (limit : Nat) : List File → File
  | [] => caller
  | callee :: rest => closeAll (enterClose caller callee limit) limit rest

/-- Nested closes preserve every register in the live prefix, including the final one. -/
theorem keep (caller : File) (limit i : Nat) (live : i < limit) (calls : List File) :
    closeAll caller limit calls i = caller i := by
  induction calls generalizing caller with
  | nil => rfl
  | cons callee rest ih => simp [closeAll, ih, enterClose, live]

/-- The compact operand and its wide escape recover the same frame-relative address. -/
def encode (offset : Nat) : Nat × Nat :=
  (min offset 255, if offset ≥ 255 then offset else 0)

def address (base : Nat) (operand : Nat × Nat) : Nat :=
  base + (if operand.1 = 255 then operand.2 else operand.1)

theorem decode (base slots depth : Nat) :
    address base (encode (slots + depth)) = base + slots + depth := by
  by_cases wide : slots + depth ≥ 255
  · simp [address, encode, Nat.min_eq_right wide, wide, Nat.add_assoc]
  · have small : slots + depth < 255 := by omega
    simp [address, encode, Nat.min_eq_left (Nat.le_of_lt small), Nat.ne_of_lt small, Nat.add_assoc]

end Window

/- A backwards pass includes reads before definitions. An exceptional exit may bypass
the definition. It therefore observes the original file, even for a destination. -/
namespace Roots

abbrev Mask := Nat → Bool

def before (read write normal abrupt : Mask) : Mask :=
  fun i => read i || (!write i && normal i) || abrupt i

def agree (live : Mask) (a b : Window.File) : Prop :=
  ∀ i, live i = true → a i = b i

def commit (dst : Mask) (result old : Window.File) : Window.File :=
  fun i => if dst i then result i else old i

theorem transfer (read write normal abrupt : Mask) (a b result : Window.File)
    (input : agree (before read write normal abrupt) a b) :
    agree read a b ∧ agree abrupt a b ∧
    agree normal (commit write result a) (commit write result b) := by
  refine ⟨?_, ?_, ?_⟩
  · intro i h
    exact input i (by simp [before, h])
  · intro i h
    exact input i (by simp [before, h])
  · intro i h
    cases hw : write i with
    | true => simp [commit, hw]
    | false => simpa [commit, hw] using input i (by simp [before, hw, h])

end Roots

/- A regexp cache hit in src/strings.zig replays the total cost instead of one debit per
match. This law applies only when the cached cost fits, as the hit guard requires. -/
namespace Match

structure Budget where
  fuel : Nat
  overdraft : Nat
  charged : Nat

def debit (b : Budget) (n : Nat) : Budget :=
  ⟨b.fuel - n, b.overdraft - (n - b.fuel), min (2^64 - 1) (b.charged + n)⟩

/-- Any split into successful matches leaves the same slice, reserve and retry charge.
The saved total is the difference of the budgets, not the difference of slice fuel alone. -/
theorem replay (b : Budget) (costs : List Nat) (fits : costs.sum ≤ b.fuel + b.overdraft)
    (bounded : b.charged ≤ 2^64 - 1) :
    let after := costs.foldl debit b
    let recorded := b.fuel + b.overdraft - after.fuel - after.overdraft
    recorded = costs.sum ∧ debit b recorded = after := by
  have batch : costs.foldl debit b = debit b costs.sum := by
    induction costs generalizing b with
    | nil => simp only [List.foldl_nil, List.sum_nil, debit, Nat.sub_zero, Nat.zero_sub,
                        Nat.add_zero, Nat.min_eq_right bounded]
    | cons n ns ih =>
      simp only [List.sum_cons, List.foldl_cons] at fits ⊢
      rw [ih (debit b n) (by simp only [debit]; omega) (Nat.min_le_left _ _)]
      simp only [debit, Budget.mk.injEq]
      omega
  simp only [batch, debit, Budget.mk.injEq]
  omega

end Match

/- The method site in src/run.zig remembers a holder and an index, never the method itself.
Model a fresh walk of the current chain. Each object maps the queried key to its current
descriptor. An exotic object may override that answer. The holder's slot check supplies
the current data value, including after a write. -/
namespace Lookup

inductive Answer where
  | data (v : Nat)
  | accessor (getter : Nat)

structure Link where
  ordinary : Bool
  keys : List Nat
  own : Nat → Option Answer
  complete : ∀ k, k ∉ keys → own k = none
  exotic : Nat → Option Answer

def walk (key : Nat) : List Link → Option Answer
  | [] => none
  | o :: rest =>
    if o.ordinary then (o.own key).or (walk key rest) else o.exotic key

def clear (o : Link) : Bool := o.ordinary && o.keys.isEmpty

/-- Every intervening link must still admit ordinary lookup and have no own keys.
This covers the one and two hops of the cache and arbitrary longer chains. -/
theorem hit (before : List Link) (holder : Link) (tail : List Link) (key value : Nat)
    (guarded : before.all clear = true) (plain : holder.ordinary = true)
    (slot : holder.own key = some (.data value)) :
    walk key (before ++ holder :: tail) = some (.data value) := by
  induction before with
  | nil => simp [walk, plain, slot, Option.or]
  | cons o rest ih =>
    simp [clear] at guarded
    have absent := o.complete key (by simp [guarded.1.2])
    simp only [List.cons_append, walk, guarded.1.1, ite_true, absent]
    exact ih (by simpa [clear] using guarded.2)

end Lookup

/- Snapshot payloads in src/snapshot.zig. Each bucket keeps its previous header and words.
The same argument works for any slot hash, including a constant hash. This models the
word transform, independently of framing, LZ compression, and checksums. -/
namespace Delta

abbrev Word := BitVec 32
structure Cell where
  header : Nat
  words : List Word

abbrev Table := Nat → Option Cell

def previous (t : Table) (bucket header : Nat) : List Word :=
  match t bucket with
  | some c => if c.header = header then c.words else []
  | none => []

def combine (op : Word → Word → Word) : List Word → List Word → List Word
  | [], _ => []
  | xs, [] => xs
  | x :: xs, y :: ys => op x y :: combine op xs ys

theorem undo (xs ys : List Word) :
    combine (· + ·) (combine (· - ·) xs ys) ys = xs := by
  induction xs generalizing ys with
  | nil => simp [combine]
  | cons x xs ih =>
    cases ys with
    | nil => simp [combine]
    | cons y ys =>
      simp [combine, ih, BitVec.sub_add_cancel]

def put (t : Table) (bucket : Nat) (c : Cell) : Table :=
  fun i => if i = bucket then some c else t i

def encode (hash : Nat → Nat) (t : Table) : List Cell → List Cell
  | [] => []
  | c :: cs =>
    let b := hash c.header
    let delta := combine (· - ·) c.words (previous t b c.header)
    ⟨c.header, delta⟩ :: encode hash (put t b c) cs

def decode (hash : Nat → Nat) (t : Table) : List Cell → List Cell
  | [] => []
  | c :: cs =>
    let b := hash c.header
    let restored := { c with words := combine (· + ·) c.words (previous t b c.header) }
    restored :: decode hash (put t b restored) cs

theorem roundtrip (hash : Nat → Nat) (t : Table) (cells : List Cell) :
    decode hash t (encode hash t cells) = cells := by
  induction cells generalizing t with
  | nil => rfl
  | cons c cs ih => simp [encode, decode, undo, ih]

end Delta

/- A heap offset selects the template or one cell's mutable suffix. A checkpoint
stores only the suffix. The host checks template identity before restore. -/
namespace Realm

abbrev Bytes := Nat → UInt8
abbrev Fleet := Nat → Bytes

def read (base : Bytes) (cells : Fleet) (cut owner offset : Nat) : UInt8 :=
  if offset < cut then base offset else cells owner (offset - cut)

def restore (cells : Fleet) (owner : Nat) (saved : Bytes) : Fleet :=
  fun id => if id = owner then saved else cells id

theorem isolation (base saved : Bytes) (cells : Fleet) (cut a b offset : Nat) (h : b ≠ a) :
    read base (restore cells a saved) cut b offset = read base cells cut b offset := by
  simp [read, restore, h]

theorem immutable (base saved : Bytes) (cells : Fleet) (cut a offset : Nat) (h : offset < cut) :
    read base (restore cells a saved) cut a offset = base offset := by
  simp [read, h]

theorem transfer (base : Bytes) (src dst : Fleet) (cut a b offset : Nat) :
    read base (restore dst b (src a)) cut b offset = read base src cut a offset := by
  simp [read, restore]

theorem firstPrivate (base : Bytes) (cells : Fleet) (cut a : Nat) :
    read base cells cut a cut = cells a 0 := by simp [read]

end Realm

/- A pinned realm elides unchanged 16-byte blocks. The reader starts with the same base.
This law concerns block contents, independent of how adjacent runs share an offset. -/
abbrev Block := BitVec 128

def changes (base now : Nat → Block) (i : Nat) : Option Block :=
  if now i = base i then none else some (now i)

theorem overlay (base now : Nat → Block) :
    (fun i => (changes base now i).getD (base i)) = now := by
  funext i
  by_cases same : now i = base i <;> simp [changes, same]

/- Compare the reference stack interpreter with real cells, including both alias directions.
The chosen differences are exact JavaScript integers. The in-flight result uses a nonempty
expression stack. Cells cross a process boundary before the caller reads their locals. -/
open Register

def reference (x y : Int) (a b : Nat) (dst : Option Nat) : String :=
  let s : State := ⟨fun i => .number (if i = 0 then x else y), [.number 37]⟩
  let sub := fun u v => Value.number (u - v)
  match load s a (fun t => load t b (stackOp sub dst)) with
  | .next r =>
    match r.slots 0, r.slots 1, r.stack with
    | .number l, .number h, .number top :: _ => s!"{l}:{h}:{top}"
    | _, _, _ => "invalid stack"
  | _ => "unexpected stop"

def main (args : List String) : IO Unit := do
  let [cell] := args | throw (IO.userError "expected the cell executable")
  let mut count := 0
  for x in [-19, 0, 73, 2147483647] do
    for y in [-31, 0, 5] do
      for a in [0, 1] do
        for b in [0, 1] do
          let expr := (if a == 0 then "x" else "y") ++ "-" ++ (if b == 0 then "x" else "y")
          for dst in [some 0, some 1, none] do
            let body := match dst with
              | some d => (if d == 0 then "x=" else "y=") ++ expr ++ ";return [x,y,37]"
              | none => "return [x,y," ++ expr ++ "]"
            let js := "function f(x,y){" ++ body ++ "} text(f(" ++ toString x ++ "," ++
              toString y ++ ").join(':'))"
            let p ← IO.Process.spawn { cmd := cell, stdin := .piped, stdout := .piped }
            let (input, proc) ← p.takeStdin
            input.putStrLn ("{\"id\":\"a\",\"source\":\"" ++ js ++ "\"}")
            input.flush
            let line ← proc.stdout.getLine
            let expected := reference x y a b dst
            unless line == "{\"status\":1,\"report\":{\"calls\":[],\"output\":[{\"text\":\"" ++
                expected ++ "\",\"type\":\"text\"}]}}\n" && (← proc.wait) == 0 do
              throw (IO.userError s!"{js}: expected {expected}, got {line}")
            count := count + 1
  IO.println s!"Register lab: {count} cells matched the stack model"
