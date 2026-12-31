# JS-030. Restore validation

**Restore validation checks that a snapshot fits its destination and that its saved execution positions agree with its heap and register programs.**

## Motivation

A checksum can detect damage to a record. It cannot establish that an offset names an
allocation, that a branch lands on an instruction or that a suspended call can resume there.
Even a well-formed record may require more stack space than the new host supplies.

These checks depend on one another. An allocation may point forward to a later allocation.
One function's instructions may refer to other functions. Restore must establish
boundaries before following those references, without executing the program or traversing cycles.

## Design

### Admission order

The [snapshot reader](../015-snapshots/README.md) builds a candidate virtual machine in host
buffers. A heap **cell** is one allocation. The enclosing host **cell** adds a scheduling
protocol outside the engine record.

Each check establishes what the next check may read. If any check fails, the host cell
discards the candidate, even if the reader already wrote into its buffers.

```mermaid
flowchart TD
    A[Check record and destination limits] --> B[Rebuild heap from base and changes]
    B --> C[Mark cell starts and check references]
    C --> D[Check programs and saved frames]
    D --> E{Phase and stage match VM pause?}
    E -->|Yes| G[Publish stopped cell]
    E -->|No| X[Discard candidate]
```

The engine checks the trailing checksum before reading the magic and version. Each read fits
the remaining input. Ordinary enum fields must match known tags. A JavaScript value enters
as 64 raw bits for later checks. Any nonzero boolean byte reads as true.

The value, frame and handler counts must fit the host arrays. The heap end `top` must lie
between 16 and the heap limit inclusive, on a 16-byte boundary. The reader reports
`OutOfMemory` for these failures, including a short or misaligned `top`.

`pinned` ends the initial realm and `frozen` ends its immutable prefix. The reader checks
the aligned cut against `top` and hashes the original base. Each replacement starts at an
aligned offset at or above `frozen` and ends at or below `pinned`.

The reader applies runs in input order. It does not require the writer's maximal disjoint
runs or a multiple of 16 for every replacement length. The packed suffix must expand to
exactly $\mathrm{top} - \mathrm{pinned}$ bytes and the record must have no remaining body bytes.

The job cursor cannot exceed the queue length and the global offset cannot be zero.
Structural failures return `BadSnapshot`. A failed read need not preserve the old buffers.
`Cell.thaw` closes its candidate and maps engine read errors to `OutOfMemory`.

### Cell extents and references

The first walk starts at offset 16. Each header must name a known kind and a size of at least
16 bytes, aligned to 16 and no larger than the remaining heap. No cell below `pinned` may
straddle that cut.

Above the cut, the reader [undoes payload differences](../016-shape-delta-compression/README.md)
only after checking the extent. It then checks string length against character width, raw
storage length and kind, object size and class, or code record size.

The collector's mark buffer normally holds a bitmap with one bit per 16-byte block. The walk
requires clear header marks and sets bits only at cell starts. This separates aligned offsets
inside payloads from actual headers.

Each `u32` covers 32 blocks, or 512 heap bytes. The bitmap therefore occupies
$W=\lceil\mathrm{top}/512\rceil$ words when it fits.

```text
mark buffer, u32 words
0                                  W                              capacity
| cell-start bitmap                | offsets of code and suspensions       |
                                    ^ also indexes closures
```

If the bitmap does not fit, a nonzero `frozen` forces rejection. Otherwise the verifier may
temporarily mark headers and clear them after checking references. This fallback relies on
the mark byte and lacks the bitmap's independent evidence of a cell start.

The next walk checks roots and fields of all cells, including unreachable cells. It checks
value tags, nonzero references for heap values, target offsets and selected target kinds.
An object-tagged value can also refer to internal code or raw storage.

The verifier checks room for property tables and collection entries, not just their starting
offsets. The subsequent program pass consumes the offset index. If the index fills, it scans
from the first omitted candidate through `top`. Running out of index space skips no checks.

### Register programs

A **program** pairs a function's bytecode with a [window map](../005-register-stack/README.md).
At instruction byte offset $p$, the bound $W(p)$ counts fixed slots $S$ plus temporary operands.
The code record declares maximum temporary depth $D$.

A **closure** pairs a function with its captured environment. A capture descriptor identifies
a local slot or enclosing capture that supplies a value to a child function.

`Program.load` checks the kinds of the code, constants, capture descriptors, names and line
storage. Parameters must fit fixed slots. Rest parameters require a nonzero parameter count.
The descriptor storage needs four bytes per capture and names need one value per slot and capture.

The function name must be a string and optional source text must use byte storage. Line data
must span whole eight-byte entries. The code pass also checks the source index against the
engine's source array.

For $L>0$ instruction bytes the allocation must hold $2L$ bytes, or $6L$ if $S+D \ge 255$.
A map byte below 255 supplies the bound directly. An escape needs a wide entry of at least
255. The all-ones `u32` denotes an invalid bound.

The validator reads instructions in byte order, not execution order. Every opcode must exist,
its operands must fit and every operand byte must lack a valid bound. Entry requires $W(0)=S$.
An instruction without a bound receives no operand or successor checks.

At every bounded instruction, $S \le W(p) \le S+D$. The validator checks local and capture
indices, constant kinds, child capture descriptors and specialized register forms. It rejects
unresolved reference instructions. A closure must name code and hold enough values for its captures.

Let $A$ equal the incoming bound minus consumed operands plus produced operands, including
variable arity. Required depth can exceed consumption when an instruction inspects operands
it leaves in place. Only the $W(p)-S$ temporary slots count toward that requirement.

| Successor | Required bound |
| --- | --- |
| Ordinary fallthrough or branch | $A$ |
| `try_begin` target | $W(p)+1$ |
| `try_finally` target | $W(p)+2$ |
| `iter_next` or `push_resume` target | $W(p)$ |

Relative targets add a signed displacement to the next instruction offset and must lie inside
the bytecode. Returns, throws, constant-assignment throws and unconditional jumps omit the
fallthrough check. Local agreement permits backward edges without executing loops.

### Saved execution positions

An **activation** stores a suspended call frame on the heap so another caller can resume it.
Its stack positions must not depend on the original caller's stack base. `pc` denotes the
instruction offset and `count` the number of saved handlers.

```text
activation values   closure  code  this  rest  promise  saved registers[n]
metadata, u32       pc       n     count reserved       (kind, pc, depth)[count]
```

Both arrays must fit their counts. The closure must refer to the same code. The saved register
count $n$ covers the fixed slots and the resume bound equals $n$ or $n + 1$. The latter leaves
a position for a supplied value.

An active frame uses an absolute base $B$ and a return slot no higher than $B$. Its closure
must match its code. The current stack end `sp` must cover $B + S$, and $S+D+16$ must be
strictly less than stack capacity minus $B$.

Every frame needs a valid bound at its instruction offset. Only the top frame must satisfy
$W(\mathrm{pc})=\mathrm{sp}-B$. The younger call occupies space above its caller, so the same equality
would reject valid suspended callers.

The validator walks active frames from youngest to oldest. A frame's saved handler count
starts its range and the previous range starts at its end. Counts cannot increase during
this walk. The final count must reach zero.

Handler depth $d$ is relative to the frame base. Its limit is $n$ for an activation or $\mathrm{sp} - B$
for an active frame. Each depth lies between $S$ and that limit inclusive.

| Handler | Additional condition |
| --- | --- |
| Catch | Target bound equals $d + 1$ for the exception. |
| Finally | Target bound equals $d + 2$ for the pending completion. |
| Iterator cleanup | No instruction target (`pc = 0`) and at least two slots remain above $d$. |

A call pause names an existing frame by its floor and that frame's return slot by its base.
Job pauses and no pause require both fields to be zero. The [cell envelope](../015-snapshots/README.md#stop-boundary)
then checks the engine pause kind against the host's phase and stage.

## Laws and invariants

- **Extent before content.** A difference decoder must not use a payload until its header establishes the full byte range.
- **Edge agreement.** Each checked successor must accept the bound its predecessor supplies. This is a local certificate, not a proof of reachability from entry.
- **Handler ownership.** Active frame ranges partition the handler array. Activation depths remain relative to the saved frame.
- **Admission.** No candidate resumes before all checks succeed. A checksum does not authenticate a record or establish that the compiler produced it.
- **Progress.** For finite representable inputs, walks advance by record, cell or instruction size. Frame and handler checks consume finite arrays without following JavaScript calls.

## Alternatives

| Design | Work | Storage and limits |
| --- | --- | --- |
| Scan from heap start for each reference | Up to one full walk per reference | Constant auxiliary space for membership checks. |
| Cell-start bitmap | One construction walk and a bit lookup per reference | One word per 512 heap bytes, rounded up. |
| Recompute reachable stack depths | Propagate effects through the control-flow graph | Requires a work list and per-offset state but distinguishes unreachable code. |
| Check the saved map | Scan instruction boundaries and compare adjacent bounds | Reuses the map without a work list. Does not derive which instructions the compiler emitted. |

The offset index trades spare mark words for fewer unrelated headers in the program pass.
Instruction scanning alone does not bound all work. Multiple closure instructions can each
require a walk over the same child capture descriptors.

## Verification

- **Rejection cases.** The [snapshot corpus](../../../src/apps/js_sim/thaw.blood) rewrites a frame
  offset to the code length, flips the entry bound and replaces the first opcode with 255.
  Each fresh record must return `BadSnapshot` despite a valid checksum.
- **Heap cases.** The same corpus plants an interior root, a split at `pinned`, invalid tags,
  a null object, a bad class, inconsistent Set counts and oversized property tables. Its mark
  buffer fits the bitmap. It does not establish equivalent fallback behavior.
- **Fuzzing.** `fuzzOne` makes up to eight edits to a nested-call snapshot and renews the
  checksum. It checks accepted heaps before and after collection. It does not execute edited
  programs or test the cell envelope.
- **Model proofs.** [Lean `Activation.first` and `Activation.move`](../018-cells/lean/Execution.lean)
  prove handler rebasing in a model. The first save assumes ownership. Neither theorem proves
  the parser or the register checks.
- **Valid continuations.** The [migration workload](../../../src/apps/cell_snap/exchange.blood) and
  [host comparison](../../../tests/migration/check.mjs) resume nested calls and a wait on the
  opposite host. The [simulation](../../../src/apps/js_sim/sim.blood) varies stops and collections.
  Neither checks every malformed edge or handler combination.

```sh
# Run the rejection corpus and migration, then explore edits and schedules.
repo run test:blood
repo run fuzz -- 0 10000
repo run sim
LEAN="$(command -v lean)" repo run proofs
```

## References

- [Record admission](../../../src/js/snapshot/snapshot.blood): `readPopulated`, `readHeap`, `Decoder.decode`
- [Heap checks](../../../src/js/gc/gc.blood): `verifyHeap`, `cellShape`, `roots`, `fields`
- [Program and continuation checks](../../../src/js/snapshot/restore.blood): `Program`, `activation`, `handlerFits`, `valid`
- [Instruction effects](../../../src/js/bytecode.blood) and [activation layout](../../../src/js/frames.blood)
- [Host agreement](../../../src/cell/cell.blood): `Cell.thaw`

### Research

[A valid checksum cannot identify an instruction boundary](research/README.md)

[Specs](../../README.md)
