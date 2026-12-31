# JS-029. Realm images

**A realm image records the initial JavaScript heap and its entry points in two encodings that restore the same bytes.**

## Motivation

Building a **realm**, the environment of globals and builtin objects, requires more than
allocating tables. Some builtins execute JavaScript to install other functions. Repeating
that work for every cell would put compilation and initialization on every startup path.

Native hosts can map bytes from an executable. A Wasm host pays to download those bytes.
These constraints favor different layouts, but a snapshot may move between hosts.

A snapshot records changes relative to a starting heap. Equivalent JavaScript behavior
alone does not suffice. The starting offsets and contents must agree.

## Design

### Recording boundary

The build runs `jsimage` on the build host. `init` installs native builtins, runs
`builtins.js` as script source 0, applies property order and removes `__intrinsics`
from the global object. Failure to execute the script normally returns `BuiltinsFailed`.

The **prelude** installs the cell interface. The recorder compiles it as script source 1
but does not call it. `Realm.host` holds the resulting function's heap offset. A **root**
is an entry point from which the collector retains allocations. This root keeps the
function and its code alive during collection.

The recorder collects temporary allocations, then [partitions the heap](../008-shared-realms/README.md)
and rewrites offsets once, before either encoding. Grouping strings, raw tables and code
puts similar bytes near each other. It also places source position tables before the
functions that describe them.

`writeImage` requires no active call frames and an empty job queue. It records neither a
continuation nor the host's buffers. A fresh cell supplies its own clock, seed and budget.
Only `Cell.start` runs or reuses the prelude and introduces source 2, the cell module.

### Custom images

Name the trusted JavaScript files in `ZEMBED_SCRIPTS`, in execution order, and the host contract ID in `ZEMBED_CONTRACT`, for any build of `tools/host.sh`. The builder runs each script once before it records the image. Bundle module imports into a classic script first. Use `globalThis` for shared names and call `tools` only from a running cell.

For Rust, set `ZEMBED_IMAGE_SCRIPTS` to absolute paths separated by the platform path separator and `ZEMBED_IMAGE_CONTRACT` to the host contract ID. For TypeScript, run `tools/host.sh core core esnext` with the same variables and register the compiled module with `Runtime.create({ tools: [javascript({ image })] })`.

For a Rust library that owns the image, enable `external-image` on `zembed`. This skips the default link step. The library's `build.rs` must run `tools/host.sh lib` in `DEP_ZEMBED_ROOT` with those variables and link the `zembedcore` library whose path it prints. Only one crate can supply the image per binary.

Keep setup synchronous and deterministic. Setup shares 10 million fuel units and a 16 MiB heap, with at most 4 MiB per script. The builder rejects queued jobs, clock reads and calls to `Math.random`. Supply time, entropy and session data at run time.

To serve bundled modules, assign an async function to `globalThis.__zembedImport` during setup. The builder removes the global and keeps the function. A cell's `import(specifier, options)` calls it with those arguments. The function must return a promise for the module namespace. The cell never reads module files.

During setup, a script can capture `globalThis.__zembedSha256`. It hashes the bytes of a `Uint8Array` view and returns a fresh 32-byte `Uint8Array`. The builder removes the global before cells run.

Change the contract ID when tool semantics change. Restore requires matching script bytes, order, contract and base heap. Keep the matching build for outstanding snapshots.

### Format version 9

Let $R$ count the fields of `vm.Realm` in declaration order, $H=4(6+R)$ and $P$
denote the used heap length in bytes. The header consists of little-endian 32-bit words.
The writer emits fields individually, not the memory layout of a structure.
The `lexical` word names the script environment for global lexical bindings. It stays zero until a script declares one.

```text
byte offset    0        4        8       12      16        20       24          H
both           | magic  | ver    | P     | jobs  | head    | len    | Realm[R]  |

stored         H                         16384                      16384 + P
               | prelude text | padding  | original heap bytes              |

compressed     H
               | LZ stream of filtered heap bytes ... |
separate file  | LZ stream of prelude text ...        |
```

`jobs` names queue storage. `head` and `len` agree at recording. Heap references are
offsets from heap byte zero, independent of the header size and load address. The build
checks little-endian targets, `u32` realm fields and $H \le 16384$ at compile time.

| Magic | Artifact | Placement |
| --- | --- | --- |
| `0x7a6a7373` | `realm.stored` | The build aligns the whole image to 16 KiB. Heap byte zero starts another 16 KiB later. |
| `0x7a6a7364` | `realm.img` | The compressed heap follows the header immediately. `prelude.lz` travels separately. |

`writeImage` zeroes the stored gap. The recorder fills its beginning with the prelude,
or returns `PreludeTooLong` if the script exceeds $16384-H$ bytes. The cell knows the
source length from the build. It retains the text for stack locations and function source
inspection, not for recompilation.

### Reversible filter

Compression works on a private copy. A **forwarding address** is the offset an allocation
will occupy after collection. In the partitioned heap it equals the allocation's current
offset. Storing it literally would vary an otherwise repetitive header at every allocation.

The filter skips the reserved first 16 bytes. At each allocation offset $a$, it replaces
`forward` with $\mathrm{forward}\oplus a$, where $\oplus$ denotes bitwise exclusive OR. This produces zero for a self-reference. Applying the same
operation on decode recovers the original word.

A function's line table holds pairs of bytecode offset and source position. The filter
replaces each pair with its componentwise difference from the preceding original pair.
The initial pair is `(0, code.pos)`. Decode adds each difference to the previous decoded
pair. Both operations wrap modulo $2^{32}$.

The walk advances by allocation size. Sizes must cover a header, respect 16-byte alignment
and fit the remaining data. A code record must fit its allocation.

The earlier line table must contain whole eight-byte pairs and end no later than the
code record's start. Decode returns `BadImage` on these structural failures.

### Stream encoding

LZ77 replaces repeated bytes with a **match**, a distance back into prior output and a
length. A **literal** is a byte carried directly. The encoder searches chains of positions
with the same four-byte hash, up to 512 candidates and 65,535 bytes back for these artifacts.

```text
token byte      high four bits: literal count     low four bits: match length - 4
sequence        token | literal extension? | literals | distance u16 LE | match extension?
last sequence   token | literal extension? | literals
```

A count of 15 adds extension bytes until a byte below 255 ends the count. Each contributes
its unsigned value. A match may overlap its own output. Decoding must reproduce the repeated
pattern, not read bytes that have yet to be produced.

The decoder rejects zero distance, a distance beyond prior output, truncated fields and
copies beyond the destination. The input must end after literals with exactly the expected
output length. Only the heap stream needs the inverse filter.

The two build paths converge on identical heap offsets. The prelude travels separately
in the compressed build because the heap filter understands cells, not source text.

```mermaid
flowchart TD
    H[Heap after collection] -->|Verbatim| S[Stored image]
    H -->|Filter then compress| C[Compressed image]
    S -->|Bind or copy| R[Heap at original offsets]
    C -->|Expand and undo filter| R
    R -->|Install realm and queue fields| V[Fresh VM]
```

### Restore and trust

`restore` checks the header length, magic and version. A stored image must have exactly
$16384+P$ bytes. The host supplies heap capacity of at least $P$ or restore returns
`OutOfMemory`. The image does not set the capacity for later allocations.

| Heap input | Action |
| --- | --- |
| Caller supplies decoded bytes | Require length $P$. Bind the optional template and copy from its prescribed boundary unless the heap already starts at that address. |
| Stored image without decoded bytes | Use the stored heap as the decoded input. |
| Compressed image without decoded bytes | Expand and invert the filter directly into the destination. This path does not bind a shared template. |

The cell supplies a template even on Wasm. Its single-threaded instance decodes the heap
and source once. Native cells use the stored heap. Restore sets `heap.top` and `pinned`
to $P$, then reinstates the queue words and realm fields. Collection cannot move this base.

Images are trusted build products. `decodeImage` checks compressed framing, not version
compatibility. `restore` trusts the correspondence between decoded bytes and the header.
Neither path validates an arbitrary object graph. The cell maps image setup failures to
`OutOfMemory`, unlike the engine's distinct `BadImage` result.

## Laws and invariants

- **Single base.** Both encodings originate from one partition. Removing framing and reversing compression must reproduce every heap byte, including the frozen boundary.
- **Quiescence.** The image holds a callable prelude, not an active prelude frame, user module or outstanding job.
- **Location independence.** Changing the heap address changes no stored reference. Changing the allocation layout requires agreement between writer and reader.
- **Compatibility.** Snapshot restore checks the decoded base hash, not the image magic alone. Source edits can shift function positions even when version 9 still describes the layout.
- **Progress.** For finite valid inputs, each sequence consumes a token and each filter step advances by at least one header. Restore needs no JavaScript execution.

## Alternatives

| Design | Benefit | Cost |
| --- | --- | --- |
| Initialize from scripts per cell | No serialized heap layout to maintain | Repeat setup, compilation and temporary allocations for every cell. |
| Store both targets verbatim | No filter or decoder on startup | Each artifact carries $16384+P$ bytes before external compression. |
| Compress both targets | One distribution format | Native hosts must expand $P$ bytes before use and lose direct file mapping. |

The two-format build pays for a $P$-byte filter copy and at most 512 KiB of compressor
tables, excluding output. A Wasm instance retains a decoded template and source. These are
storage costs from the implementation, not measurements of download size or startup time.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Exact expansion | [Encoder](../../../src/apps/jsimage/main.blood) | Decodes the compressed heap and compares it byte for byte with the partitioned heap. A difference returns `RealmMismatch`. This checks the current build input, not all streams. |
| Same snapshot base | [Migration driver](../../../tests/migration/check.mjs) and [workload](../../../src/apps/cell_snap/exchange.blood) | Differential (2 hosts): `pause`, `capture`, `exchange`, `aggregate` and `wait` cross native and WASI in both directions. Two resumed branches must match the uninterrupted report and fuel. |
| Base-relative changes | [Lean `overlay`](../018-cells/lean/Execution.lean) | Proves reconstruction from changed 128-bit blocks given the same base. It does not prove hash uniqueness, compression or the engine's parser. |
| Artifact limits | [Linux budgets](../../../bench/budgets.txt) | `budget` caps the stripped native cell at 2,175,000 bytes, JavaScript Wasm at 780,000 bytes and dual-parser Wasm at 796,000 bytes. These limits cover whole artifacts. |

The migration comparison uses one build. It does not establish compatibility between
revisions. A snapshot from the earlier binary tests that separate claim. The build's heap
comparison does not include the separately compressed source text.

```sh
# Record both encodings and exchange snapshots between hosts.
repo run test:hosts
# Check the abstract overlay and Linux artifact limits.
LEAN="$(command -v lean)" repo run proofs
repo run budget
```

`repo run test:image` checks custom images across native and Wasm processes.

## References

- [Initialization and format](../../../src/js/engine/engine.blood): `init`, `writeImage`, `filterImage`, `decodeImage`, `restore`
- [Heap records](../../../src/js/heap.blood) and [image partition](../../../src/js/gc/gc.blood)
- [Stream codec](../../../src/js/lz.blood): `compress`, `decompress`
- [Cell template](../../../src/cell/cell.blood): `realmHeap`, `create`, `start`
- [Snapshot base check](../../../src/js/snapshot/snapshot.blood): `readHeap`

### Research

[Compression of realm images, linked Wasm modules and cell snapshots](research/README.md)

[Specs](../../README.md)
