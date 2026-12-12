# zembed

[![Uphill](https://img.shields.io/endpoint?url=https%3A%2F%2Fwevm.github.io%2Fzembed%2Fuphill%2Fmain%2Fbadge.json)](https://wevm.github.io/zembed/uphill/main/)

A small embeddable JavaScript engine in Zig. It does no I/O, takes every buffer from its host up front, stops between any two instructions on a fuel budget, and writes a whole paused run to a snapshot that another process thaws. It ports the design of [djs](https://github.com/earendil-works/djs) at `21eda41a` and is checked against [quickjs-ng](https://github.com/quickjs-ng/quickjs) and test262.

## Features

- **No I/O.** The host supplies the heap, the stack, and every effect. The engine allocates nothing after `init` except compiler scratch.
- **Fuel and slices.** A run stops between two instructions when its fuel runs out, and a sliced run spends exactly what an unsliced run spends, which a Lean proof states for every program.
- **Snapshots.** A cell paused on a host call writes itself to bytes, and a fresh process thaws them and continues.
- **Cells.** A cell runs a module that awaits nested host calls, with no thread and no callback.
- **Small.** `zembed-cell.wasm` is about 800 KB after `wasm-opt -Oz`, and a cell process starts in about 1.6 ms.
- **ES2025 and later.** The engine passes 38,253 tests of test262 over djs's active set.

## Install

Zig 0.17.1 is required.

```sh
# Add zembed to build.zig.zon
zig fetch --save git+https://github.com/wevm/zembed
```

Then import its modules in `build.zig`:

```text
const zembed = b.dependency("zembed", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zembed", zembed.module("zembed"));
exe.root_module.addImport("cell", zembed.module("cell"));
```

## Usage

The engine runs scripts in buffers the host owns. A script's functions come back as values the host calls ([examples/evaluate.zig](examples/evaluate.zig)).

```zig
    // A script defines a function on the global object. Each result comes back as an
    // `Outcome`, never as a Zig error for a JavaScript failure.
    const source = "function sumSquares(n) { let s = 0; for (let i = 1; i <= n; i++) s += i * i; return s }";
    if (zembed.evaluate(engine, gpa, source, .script, 1) != .value) return error.Unexpected;

    // The host reads the function from the global object and calls it with a number.
    const global = zembed.heap.Value.object(engine.realm.global);
    const f = try zembed.vm.getProp(engine, global, try engine.key("sumSquares"));
    const outcome = zembed.call(engine, f, .undefined, &.{zembed.heap.Value.number(6)});
```

## Walkthrough

### Cells

A cell runs a module that awaits host calls. It reports each call, and the host settles it later. The cell writes a snapshot while it waits, and a fresh cell thaws it ([examples/cell.zig](examples/cell.zig)).

```zig
    var cell = try cell_mod.Cell.open(.{ .seed = 1 });
    // `tools.lookup` is a nested call: the promise waits until the host resolves call 1.
    const source = "const n = await tools.lookup({ key: 'answer' }); text(`answer: ${n}`)";
    if (cell.start(cell_mod.empty_context, source) != .waiting) return error.Unexpected;
```

### Cell processes

`zembed-cell` runs cells in their own process. It reads one JSON request per line on stdin and writes one line per completion. `zembed-cell.wasm` serves the same cells to JavaScript hosts.

```sh
# Build zembed-cell and zembed-cell.wasm
zig build install wasm -Doptimize=ReleaseSafe
# Run one cell
echo '{"id":"a","source":"text(1 + 1)"}' | zig-out/bin/zembed-cell
```

## Development

```sh
# Compile everything and run the integration checks
zig build verify -j8
# Model-check the TLA+ packets, walk their labs, and plant their bugs
zig build spec lab mutate -Dtla2tools=$TLA2TOOLS_JAR
# Check the Lean proof and compare its model with the Zig core
zig build proofs -Dlean=$(which lean)
```

[AGENTS.md](AGENTS.md) lists every check and the rules a change follows. [bench/README.md](bench/README.md) holds the benchmarks against djs, quickjs-ng, and ibex. [DECISIONS.md](DECISIONS.md) records what each change established.

## License

MIT or Apache-2.0. The engine ports djs (MIT or Apache-2.0, `src/LICENSE-djs`), and its math library carries the fdlibm and ARM optimized-routines notices (`src/LICENSE-fdlibm`, `src/LICENSE-optimized-routines`). quickjs-ng (MIT, `vendor/quickjs-ng/LICENSE`) is the test oracle and ships in no artifact.
