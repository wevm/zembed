# Engine specs

Start with [005. The register stack](005-register-stack/README.md). Follow a value across a call,
then find out why one extra register can multiply the space for a function's register map by five.

The [engine](../src/zembed.zig) runs JavaScript in buffers the host supplies. The
[cell](../src/cell/cell.zig) adds a protocol for a module that calls back into its host.
The first example in [evaluate.zig](../examples/evaluate.zig) needs no cell.

## Reading order

Linked titles open chapters. Plain titles reserve numbers for topics that still need a chapter.
The source links show where each design lives today.

| Spec | Question | Start in the code |
| --- | --- | --- |
| 000 Overview | What belongs to a run, the engine and the host? | [Engine](../src/zembed.zig) |
| 001 Values | How does a number share a word with a tagged reference? | [Value](../src/heap.zig) |
| 002 Heap | Why address objects by offset instead of pointer? | [Arena](../src/heap.zig) |
| 003 Compiler | How does one pass handle a capture it discovers late? | [Compiler](../src/compiler.zig) |
| 004 Bytecode | Which rewrites preserve jumps and error locations? | [Peephole pass](../src/peephole.zig) |
| [005 Register stack](005-register-stack/README.md) | How can two calls use register zero? | [Windows](../src/registers.zig) |
| 006 Function calls | Where do results, exceptions and captured locals go? | [Frames](../src/vm.zig) |
| 007 Garbage collection | Which references survive a move? | [Collector](../src/gc.zig), [liveness](../src/liveness.zig) |
| 008 Shared realms | What can two instances share without sharing writes? | [Heap](../src/heap.zig) |
| 009 Objects | When can a property lookup skip a prototype? | [Lookup](../src/vm.zig), [proxies](../src/proxy.zig) |
| 010 Generators | How does a suspended frame move to a new caller? | [Generators](../src/generator.zig) |
| 011 Promises | Which reaction runs next? | [Job queue](../src/promise.zig), [laws](../spec/jobs/DESIGN.md) |
| 012 Modules | How can imports form a cycle? | [Linker](../src/modules.js), [laws](../spec/modules/DESIGN.md) |
| 013 Fuel | Why can a match exceed a slice but still respect the budget? | [Fuel](../spec/cellrun/Fuel.lean) |
| 014 Transient tiering | When can the VM discard an optimized loop? | [Loops](../src/loop.zig) |
| 015 Snapshots | Can another host finish a synchronous call twice? | [Migration](../tests/migration/check.mjs) |
| 016 Shape-delta compression | Why compare heap headers before compression? | [Codec](../src/snapshot.zig) |
| 017 Embedding | Who owns memory, clocks and effects? | [Zig host](../examples/evaluate.zig) |
| 018 Cells | How does a host distinguish a pause from a wait? | [Protocol](../spec/cellrun/DESIGN.md) |

## Further reading by design decision

| Spec | Question | Start in the code |
| --- | --- | --- |
| 019 Dispatch | When is a separate branch per instruction worth the code size? | [Dispatch](../src/run.zig) |
| 020 Instruction retry | How can a collection interrupt a call without a second charge? | [Simulation](../tests/sim/zjs.zig) |
| 021 Loop specialization | Why cache repeated fields instead of their sum? | [Projections](../src/loop.zig) |
| 022 Reconstructive execution | Why leave the last iteration to ordinary execution? | [Traces](../src/trace.zig) |
| 023 Arrays and collections | When can a callback skip its frame? | [Dense loops](../src/array_loop.zig), [sort](../src/natives.zig) |
| 024 Binary data | What if a callback detaches a buffer? | [Typed arrays](../src/typed.zig) |
| 025 Numbers | How does a fast remainder preserve negative zero? | [Arithmetic](../src/ops.zig) |
| 026 Strings | When can a byte scan replace a UTF-16 walk? | [Strings](../src/strings.zig) |
| 027 Regular expressions | What does a cached match cost in fuel? | [Match spans](../src/strings.zig) |
| 028 JSON | How does a key prediction survive a change of field order? | [Parser](../src/json.zig) |
| 029 Realm images | Why transform line tables before compression? | [Image writer](../src/zembed.zig) |
| 030 Restore validation | What must a resume point satisfy beyond a checksum? | [Validator](../src/restore.zig) |
| 031 Prepared modules | How can code survive a change of session data? | [Launch](../src/cell/cell.zig) |

## Spec numbers stay with their subjects

The folder prefix is the spec number. Append the next number for a new subject. Never reuse a
number or renumber a folder to change the reading order. Link related chapters from the index.

Use the [chapter template](template.md) for a new spec. Keep laws in [spec/](../spec/),
tests in [tests/](../tests/) and results in [bench/](../bench/README.md). Update the chapter
and check its links when a change affects a claim.
