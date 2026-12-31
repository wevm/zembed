# AGENTS.md

Follow the [Uphill rules](.agents/uphill/rules.md), which `uphill rules --write` rewrites from each metric's `description`: @.agents/uphill/rules.md

Zembed is one embeddable runtime for agents. A `Runtime` holds JavaScript, a shell, Python, files, network and the application's own tools, and every language reaches the same ones. Permissions and limits are features of that runtime. A hand is a machine that runs commands for the agent. A tool can send it any command. Under `spawn`, the harness also receives each command the runtime lacks or `hostCommands` lists, and can run it on a hand. The standalone engine does no I/O and takes every buffer from its host. The [machine overview](specs/core/000-overview/) separates the SDK from proposed contracts.

> **Keep lessons with their subject.** Update this file for workflow corrections and conventions in the same change. Put hard-won tool and environment facts in **Learned facts**. Keep design research with the [specs](#documents).

## Commands

```sh
zig build test                     # all Verify test groups on this host
zig build --help                   # list test groups by language and concern
zig build                          # zig-out/bin/zembed-cell
zig build check                    # compile everything, run nothing
zig build test:zig                 # engine checks, examples, migration and simulation
zig build examples                 # build and run each program in examples/
zig build jsdiff                   # tests/js on the engine against their recorded replies, byte for byte
zig build jsdiff -Djscase=NAME     # one case
zig build jsmod                    # ES module graphs against their recorded output
zig build sim                      # the deterministic simulation over its gate seeds
zig build sim -Dseed=N             # replay one seed with its trace
zig build sim -Dfull               # the full seeds
zig build tidy                     # layering, purity, banned and deprecated APIs, zig fmt, prose
zig build abi                      # each SDK's codes, names and bounds from src/abi/contract.zon
zig build trace                    # every law has an invariant, a mutation, and a test
zig build wasm                     # the engine's cell for JavaScript hosts through wasm-opt -Oz
zig build core-wasm                # the runtime core's modules for the TypeScript SDK
zig build core-wasm -Dcore-lib=web -Dcore-intl=true   # one library's modules, which -Dcore-wasm=DIR stages
zig build core-wasm -Dpy-ext=DIR   # each C extension directory in DIR, and the C runtime, in the Python core
zig build test:python:capi-rt      # the C runtime's program natively and on wasm against the host's libc
zig build test:python:ext -Dpy-ext=DIR -Dpyext-site=SITE -Dpyext-tests=TREES   # numpy's and pandas' tests
zig build bench-files -Doptimize=ReleaseSafe   # warm private file operations through the Zig SDK
zig build budget                   # the sizes of zembed-cell and the wasm against bench/budgets.zon
zig build spec lab -Dtla2tools=$JAR -Djava=$(which java)   # TLC verdict tables and the lab walks
zig build mutate -Dtla2tools=$JAR  # plant each recorded bug and require its check to catch it
zig build mutate -Dpackets=sim-zembed -Dmutate-shard=0/4      # one shard of the sim's planted bugs
zig build mutate -Dpackets=sim-shell  # the shell sim's planted bugs
zig build mutate -Dpackets=sim-inspect  # inspection's planted bugs against execution
zig build mutants                  # plant each packet's bugs in a copy of the tree against their integration checks
zig build proofs -Dlean=$(which lean)   # the Lean proof, its planted bugs, and the fuel lab
zig build test:zig:sdk             # the Zig SDK suite on the default and Node images
zig build test:zig:sdk -Dsdk-filter=TEXT   # only the SDK tests whose name holds TEXT
zig build test:zig:coverage -Dtest262-coverage=DIR   # kcov line floors for src/sdk and src
zig build test:js -Dtest262-kcov   # test262 under kcov, its report in zig-out/coverage/test262
zig build test262 -Dtest262=PATH   # test262 over djs's active set, against tests/test262/zembed-failures.txt
zig build fuzz-snapshot --fuzz=10K # search the snapshot reader past its checksum
zig build fuzz-thaw --fuzz=10K     # thaw forged cell snapshots and run them
zig build fuzz-store --fuzz=10K    # search private file recovery past its authentication tag
zig build fuzz-shell -Dshell-fuzz=awk --fuzz=100K   # search one of the shell's parsers, one binary per target
zig build unicode -Ducd=DIR        # src/unicode.bin from the Unicode 17.0.0 database files in DIR
zig build cell-metrics -Dcell-metrics-djs=PATH -Dcell-metrics-ibex=PATH   # metric lines for Uphill and bench/README.md
zig build cell-memory -Dcells=10000 # Linux fleet memory through host waits, bursts and recycle
zig build verify -j8               # check, test, examples, jsdiff, sim, tidy, trace, wasm, budget
zig build bench-metrics            # one round of native and Wasm execution for Uphill
uphill                             # Cells, Benchmarks, Wasm and the packs
```

- `verify`, `spec`, `lab`, `mutate`, `proofs`, and `test262` fail, never skip, when a tool is missing. `tools/ci/install.sh <dir>` installs the pinned Zig, tla2tools.jar, Binaryen, and Lean with their sha256 checks and prints their paths.
- `zig build` caches its configuration without the environment, so pass `-Dtla2tools=`, `-Dwasm-opt=`, and `-Dlean=` on the command line, as CI does.
- CI runs on 2-vCPU Linux runners and 3-vCPU macOS runners. Every Verify job stays under 5 minutes. Time a job on 2 cores (`taskset -c 0,1`) before adding work to it.
- Build tools that cross Linux CI jobs with `zig build --build-file metrics.zig metric-tools`. Runners can differ in CPU features, and `-Dcpu` does not target `b.graph.host` tools.
- **Run the tests of the features a change touches, then push to `main`.** Skip the rest of the suite. Run the narrow Nightly checks in [CI](#ci) before pushing.
- **Write the tests.** Every behavior change adds or edits a test, and every new check plants a bug that it catches.

## CI

Three workflows split the checks.

| Workflow | Trigger | Runs |
| --- | --- | --- |
| Verify (`verify.yml`) | each push and pull request | tidy, laws, examples, jsdiff, benchmark smoke, the committed checkpoints of each release, the Zig SDK suite, TypeScript lint and types, Rust, Swift tests, and a sample of test262, shell and Python |
| Nightly (`nightly.yml`) | daily at 15:41 UTC, and dispatch | everything else: full test262, shell and Python under kcov, coverage, corpora, simulations, size budgets, the TypeScript suites and SDK parity on the shipped core modules, macOS, Swift parity and iOS, models, proofs, mutations, fuzzing, regrtest, numpy and pandas tests, and metrics |
| Release (`release.yml`) | Verify passing on a push to `main`, and dispatch | the SDK assets of the commit that passed, then the tag, npm, the GitHub release and crates.io |

Verify jobs stay under 5 minutes, and every Nightly and Release job under 7, which `timeout-minutes: 7` enforces. Release finishes in under 7 minutes. A job that outgrows its budget splits into shards or one suite per job, named `Area · part` with one-based shard numbers.

- **Release publishes each push to `main` that passes Verify.** Nightly does not gate a release. A dispatch releases a commit only once Verify passed on it. Pushes close together release once, with every commit since the last tag.
- **Finish an unfinished release with a new dispatch on the tag's parent commit.** A rerun of failed jobs reuses the old plan, which names the commit before the tag, so its publish step builds a second release commit and fails on the existing tag. `gh workflow run release.yml -R wevm/zembed -f ref=$(git rev-parse vX.Y.Z^)` resumes from the tag.
- **npm's trusted publisher names `release.yml`.** npm checks the file name of the top-level workflow, not the called one. A move of `npm publish` to another top-level workflow needs the same change on npmjs.com, or the publish fails with `ENEEDAUTH`.
- **Before pushing, run the narrow Nightly checks for the touched area.** Run one named target or prefix from the table below, never `verify` or a whole suite.
- **After pushing, subscribe to the next Nightly run.** Fix any failure the commit caused before other work.
- **At the start of work, check the latest Nightly.** If it is red, find the commit that broke it, then fix or report it first.

```sh
# Check the latest Nightly, and dispatch a release or a dry run of one.
gh run list -R wevm/zembed -w Nightly -L 1
gh workflow run release.yml -R wevm/zembed -f ref=main
gh workflow run release.yml -R wevm/zembed -f ref=main -f dry-run=true
```

A dry run builds and checks every asset without tagging or publishing, and runs on a commit without a passing Verify.

| Area | Narrow check before pushing | Nightly job |
| --- | --- | --- |
| The engine (`src/*.zig`, `builtins.js`, `modules.js`) | `zig build test:js -Dtest262-only=built-ins/RegExp` for the touched area, `zig build jsmod`, `zig build sim` | Coverage, Linux, Simulation |
| Promises, modules or the run protocol | `zig build mutate -Dpackets=jobs`, `modules` or `cellrun` with `-Dtla2tools=` | Models |
| The cell (`src/cell`) | `zig build mutate -Dpackets=sim-zembed -Dmutate-shard=0/5` | Mutations · simulation, Simulation |
| The shell (`src/shell`) | `zig build test:shell:conformance -Dshell-only=oils/` for the touched suite, `zig build mutate -Dpackets=sim-shell -Dmutate-shard=0/9` | Coverage, Mutations · simulation |
| Python (`src/python`) | `zig build test:python:conformance -Dpython-only=basics/`, `zig build test:python:regrtest -Dpyregr-only=test_json` | Coverage, Python regrtest |
| Files and the store (`src/files`, `src/sdk`) | `zig build test:zig:sdk -Dsdk-filter=TEXT`, `zig build mutate -Dpackets=mounts` | Linux, Models |
| A module or binary that can grow | `zig build budget`, and `zig build budget-intl` for the core modules | SDKs |
| Intl (`src/intl`, `src/lib/intl`) | `zig build test:js -Dtest262-only=intl402/NumberFormat` for the touched area, `zig build test:zig:intl-parity`, `zig build budget budget-intl`, and the Swift parity run on a Mac | Coverage, Linux, SDKs, Swift |
| Host APIs or bindings | `zig build test:ts:e2e` for TypeScript, `zig build test:sdk:conformance`, and for Swift `swift test` and `ZEMBED_SWIFT_PARITY=bindings/swift/.build/debug/Parity node tests/sdk/parity.ts` on a Mac | SDKs, Swift |
| The TypeScript compiler | `zig build type-parity -Dtype-count=10000` | TypeScript compiler |
| Snapshots or a parser of outside bytes | its fuzz target, such as `zig build fuzz-snapshot --fuzz=10K` | Fuzzing |
| Coverage of `src` or `src/sdk` | `zig build coverage-zig` | Coverage |

## Declaring work ready

Do not say the work is ready, done, or complete until every item holds:

1. The change adds or edits the tests that cover it, Verify passes on the pushed commit, and the next Nightly passes.
2. Every new check has a planted bug in its table, which `mutate` requires it to catch.
3. The commit body records what the change establishes, the commands, the numbers, and answers to the review questions below.
4. Any difference from an oracle is stated in the code that makes it, in the commit body, and, for a recorded reply, in `tests/js/departures.txt`.
5. Sizes still meet `bench/budgets.zon`, or the entry explains why a budget moved.
6. A change that moves test262 in CI updates `tests/test262/zembed-failures.txt` only for intended changes.
7. A user-facing feature has an example in `examples/`, which `zig build examples` runs, and a section in its guide under `site/src/content`. It changes the README only when it adds a tool (see Docs, README).

## Review questions

Answer these questions in the commit body in one line each:

- **Best practice.** Which rule in **Zig rules** or **Prose** below, or which pattern in djs or a leading engine, does this follow? Where it departs, why.
- **Best approach.** Which alternative was considered and why it lost.
- **Scales.** What grows with sources, heap bytes, jobs, or modules, and what bounds it.

## Verification

Nightly runs every row, and Verify runs a sample. Use a row to find where the change's tests belong.

| Change | Checks that must pass | Evidence to record |
| --- | --- | --- |
| The engine (`src/*.zig`, `builtins.js`, `modules.js`) | `jsdiff`, `jsmod`, `sim`, `mutate -Dpackets=sim-zembed`, `test262`, `budget` | cases and seeds run, test262 count, sizes |
| Promises and the job queue (`promise.zig`) | the row above, and `spec lab mutate -Dpackets=jobs` | TLC rows, states and edges walked, mutations caught |
| Module evaluation (`module.zig`, `modules.js`) | the engine row, and `spec lab mutate -Dpackets=modules` | the same |
| The run protocol (`src/cell/cellrun.zig`) | `spec lab mutate -Dpackets=cellrun`, `proofs`, `sim` | the same, and the fuel lab's cases |
| The cell (`src/cell`) | `examples`, `jsdiff`, `sim`, `mutate -Dpackets=sim-zembed` | the command and its output |
| Public host APIs or their bridges | [Host parity](#host-apis), [TypeScript](bindings/ts/AGENTS.md) and [Rust](bindings/rust/AGENTS.md) checks, the Zig SDK examples, and `swift test` on a Mac | Shared cases, example output and any host differences |
| Uphill metrics or pins | `uphill rules --write`, then `uphill check` | The generated diff and any skipped metrics |
| The snapshot format (`snapshot.zig`) | `sim`, `fuzz-snapshot --fuzz=10K`, `mutate -Dpackets=sim-zembed` | inputs searched, failures |
| A parser of outside bytes | its fuzz target with a committed corpus | inputs searched, the oracle |
| The shell (`src/shell`) | `test:shell:conformance`, `fuzz-shell`, `sim`, `mutate -Dpackets=sim-shell`, `mutate -Dpackets=sim-inspect` | cases passing, inputs searched, seeds run |
| Anything that can change size or speed | `budget`, `cell-metrics` on Linux | the bench table |
| Markdown | `tidy` | none |

**Design each test to fail on a plausible wrong implementation.** Name the likely mistake first, then pick an input where the right and wrong answers differ: both sides of a bound, a slice that ends inside a match, a collection between two allocations of one operation, a snapshot taken in a generator.

**Derive expected values from outside the code under test.** Expected output comes from the replies recorded from quickjs-ng (`tests/js/*.out`, `expect` in `tests/js/modules.txt`), djs's recorded output (`//=` lines in `tests/js`), test262, a TLA+ model, the Lean model, or a hand computation written in the test. Never run the engine to produce the expectation it is then checked against.

**Plant the bug before trusting the check.** For a law, the planted bug lives in `specs/<series>/<chapter>/tla/mutations.json`, and `zig build mutate` keeps it caught. For the sim, it lives in a `tests/sim/` or `specs/<series>/<chapter>/dst/` table. For other checks, apply the bug by hand, watch the check fail, revert, and record the bug in the commit body.

**A bug fix lands with one regression test that fails without the fix.** Prefer a case in `tests/js` or a sim seed over a new kind of test.

## Adding a feature

Answer these in order before writing code. If one has no answer yet, write the contract first.

1. **Which layer owns it?** Semantics go in the engine, the run protocol in `cellrun`, and the cell's host surface in `src/cell`. See **Layers**.
2. **Which oracle owns the behavior?** ECMA-262 first, then djs at `21eda41a`, then the replies recorded from quickjs-ng at `a71d444b`. Cite upstream paths and revisions in the commit body.
3. **Is it stateful across host calls?** A protocol the host drives step by step needs a proof packet before it is wired in.
4. **What bounds it?** Name the buffer, the cap, or the loop maximum, and the outcome when it is reached.
5. **Does it change the image or snapshot format?** Bump `image_version` and say so in the commit body.
6. **Does it differ from an oracle?** State the difference and its reason in the module's `//!` comment first.
7. **How will it be proved?** Pick the rows of the verification table and the bug you will plant.

## Oracles

Each upstream is pinned in `oracle.lock` and has one job:

- **ECMA-262 and test262** decide semantics. `zig build test262` runs djs's active set at test262 `7ab7fafa`.
- **djs** (`earendil-works/djs` `21eda41a`, MIT or Apache-2.0, `src/LICENSE-djs`) owns the engine's design: NaN-boxed values, a relocatable heap of 32-bit offsets, fuel, snapshots, and the builtins' structure. Its recorded output settles behavior where the recorded replies depart from ECMA-262.
- **Recorded replies.** quickjs-ng at `a71d444b` was the live oracle of `jsdiff` and `jsmod` until jxom removed it. Its replies stay frozen in `tests/js/*.out` and in each graph's `expect`. A new or edited case needs replies written by hand from ECMA-262 or djs, never from the engine.
- **A disagreement is a bug in one engine.** Find which against ECMA-262. Never normalize it away. A deliberate departure goes in `tests/js/departures.txt` with its reason.
- **Bumping a pin is its own change.** It updates `oracle.lock`, reruns `jsdiff`, `jsmod`, and `test262`, and lists every drift in the commit body.

## Layers

```text
src/             the engine: pure, no std.Io, no clock, no entropy, no allocation after init
src/zembed.zig   the engine's surface: init, restore, evaluate, compile, call, runJobs, proceed
src/cell/        the cell: cellrun (the pure run protocol), cell.zig (a cell on the engine),
                 main.zig (the cell process),
                 wasm.zig (the cell for JavaScript hosts), prelude.js (the cell's globals)
src/files/       the private volume and page pool, no host I/O
tools/           jsdiff, jsgen (the sim's cells), jsmod, test262, jsimage, unicode, tlc, graph, mutate, trace, tidy
tests/js         the cell corpus with its recorded replies, and the module graphs
tests/sim        the deterministic simulation and its planted bugs
tests/labs       the labs that walk the real code along TLC's state graphs, and the fuel lab
specs/           numbered specs with their models, proofs and mutations
bench/           the cell metrics, the size budgets, and their README
examples/        programs on the public modules, run by `zig build examples`
vendor/          test262, checked out by `zig build test262`, never committed
```

- **`zig build tidy` enforces the layering.** A file directly under `src` imports only `std`, `builtin`, `root`, and its siblings, and uses no `std.Io` beyond an in-memory `Writer` or `Reader`, no clock, entropy, process, thread, or page allocator. `src/cell/cellrun.zig` imports only `std`.
- **The host owns every effect.** The cell reads the clock and entropy, and the host settles nested calls. The engine never opens a file, a socket, or a process, so the same code runs natively and in wasm.
- **Decisions live in a `step`.** `cellrun.step` takes a state and an event and returns a plan, and the cell carries it out. That is what lets a lab rebuild state from plans alone.
- **Tools.** Write the shell, its utilities and the Python interpreter from scratch in Zig. Use other implementations only for comparison. Tools share runtime grants and limits and own their continuations. Never fall back to host executables.
- **The runtime.** "The runtime" always names a `Runtime`, which holds the tools, files, grants and limits. Qualify every other meaning: the C runtime of the Python extensions, the host (Node.js, Bun or a browser) and a setup image. Use "sandboxed" and "sandboxing" only for the limits on what code reaches.
- **Public modules.** Use `Runtime` as the only SDK entry point for execution. Keep the standalone Zig `zembed` and `cell` modules independent of `Runtime`.

## Proof packets

Keep runtime chapters in `specs/core/` without an `os-` prefix. Put interpreter chapters in `specs/javascript/`, `specs/shell/` or `specs/python/`. Number each series from `000` for its overview. Link each chapter from the [index](specs/README.md).

Keep each packet with its chapter. Keep law IDs and `-Dpackets` names independent of chapter numbers. For example, `cellrun` selects `specs/javascript/018-cells/` and `execution` selects `specs/core/001-execution/`.

Keep the chapter in `README.md`. Put models and lab mutations in `tla/`, proofs and their checks in `lean/`, and simulation cases in `dst/`. Link shared runners under `tests/`. In spec chapters, use ASCII for layouts and Mermaid for flows.

1. **`README.md` with numbered laws.** One law per line in the form `- **C1. Statement.** Inv `Name`. Mutation `spec:x`, `code:y`. Test `sim:zembed`.`, which `tools/trace.zig` parses. The test is an integration test: `sim:NAME`, `jsdiff:NAME`, or `jsmod:NAME`. A law whose bug no host can reach names `lab:NAME`. jxom approves the laws.
2. **A TLA+ spec** (`<Packet>.tla`) whose invariants are named after the laws, with configs and expected TLC verdicts in `check.tsv`. A `-` verdict must pass. An invariant name must be the one violated. A row at large bounds ends in `deep`, so only `-Dfull` checks it. Witness configs assert a reachable state, so a vacuous spec fails.
3. **Spec mutations.** For each law, a `<packet>-mutation-<name>.cfg` that TLC must reject by that law's invariant.
4. **The code**, with each rule commented by the law it serves.
5. **A lab** (`tests/labs/<packet>_lab.zig`) that walks the real code along every edge of the TLC state graph and compares states, then takes random walks.
6. **Code mutations.** For each law, a find and replace in `specs/<series>/<chapter>/tla/mutations.json`. `find` must match exactly once. Its `check` holds the `zig build` arguments of the integration test that must catch it. `zig build mutate` requires the lab to catch it, and `zig build mutants` requires the integration check to catch it.
7. **Traceability.** `zig build trace` fails when a law lacks an invariant, a mutation, or a test, or when its mutation's `check` does not run that test.

**Proofs.** TLC checks the models within bounds. Where a law rests on a claim about every input, a Lean file proves it with no bound, in core Lean with no library. `specs/javascript/018-cells/lean/Fuel.lean` proves that a sliced run ends as an unsliced run. `zig build proofs` requires each file to check with no output, plants each bug in `specs/javascript/018-cells/lean/proofs.mutations.json` and requires the proof to break, and runs the fuel lab, which compares the Zig core with the Lean model's executable definitions over every program up to 5 steps, every budget up to 6, and every slice up to 4. The Lean model is the oracle, as AWS's Cedar checks its Rust against its Lean model.

Use these evidence words and no others: proved, model-checked (bounds), compile-time checked, exhaustively tested (domain), conformance-tested, simulated, fuzzed, differential (N). Give the bound or domain every time.

## Simulation

`tests/sim/zembed.zig` is a deterministic simulation of cells on the engine, one seed per run. Even seeds generate a cell with `tools/jsgen.zig`, and odd seeds take a case of `tests/js`. Each seed runs a reference, then repeats it under schedules that draw fuel slices, snapshot and thaw at pauses and waits, force collections with the heap verified, shrink the heap, and fail allocations at random though the heap has room (`Heap.inject`).

- **Every check is a property, not an expected output.** Equal runs, equal fuel, the snapshot fixed point, a verified heap, no phantom budget, slices that pause, and refusals at the wrong phase. The `//!` comment of `tests/sim/zembed.zig` lists them.
- **A failure replays from its seed and commit.** `zig build sim -Dseed=N` prints the trace. CI also runs seeds drawn from the commit hash, as TigerBeetle's VOPR does, and a seed that ever fails joins the gate seeds.
- **Planted bugs keep the sim honest.** Each `tests/sim/` or `specs/<series>/<chapter>/dst/` table plants bugs in one file, and `tests/sim/zembed_check.sh` must fail on each within `mutate_seeds` seeds.

`tests/sim/shell.zig` simulates the shell's processes and volume, one generated script per seed. Each seed runs a reference that must print what bash 5.3.9 prints, then repeats it under drawn schedules and one failed volume call.

Its root declares `shell_schedule` and `volume_fault`, which `src/shell/jobs.zig` and `src/files/volume.zig` read at comptime, so no shipped build holds the hooks. `shell_sim print` writes the scripts for a bash run, and `tests/sim/shell_check.sh` checks the `sim-shell` tables.

## Zig rules

These rules come from TigerBeetle, Ghostty, fx, zempo, Bun, libxev, ZLS, the Zig standard library, and the 0.15 to 0.17 release notes. They were collated on 17 Nov 2026 by reading source and notes, not by compiling, so a claim marked unverified needs a check before code depends on it. Explain any departure from these rules in the commit body. The current stable Zig is **0.17.1**, released 2026-11-02 ([download page](https://ziglang.org/download/), `index.json`).

Citation keys:

- **RN15 / RN16 / RN17**: release notes for [0.15.1](https://ziglang.org/download/0.15.1/release-notes.html), [0.16.0](https://ziglang.org/download/0.16.0/release-notes.html), and [0.17.0](https://ziglang.org/download/0.17.0/release-notes.html), cited by section name.
- **TS**: TigerBeetle [TIGER_STYLE.md](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md). zempo vendors it unmodified (diff-checked).
- **TB / GH**: paths in TigerBeetle at `a2a3c706` and Ghostty at `5ebe501a`.
- **fx / zempo**: paths in fx at `1ed36ddd` and zempo at `9b5e9a56`.
- **std**: the Zig 0.17.1 tarball, `lib/std` and `doc/langref.html`.

### Version

- **Pin 0.17.1 and check `zig version` first.** `build.zig` does this at comptime. Neither 0.16 nor 0.17 enforces `minimum_zig_version`, so a wrong compiler "fails late and misleadingly" (fx `.fx/skills/zig/SKILL.md`). Ghostty also pins 0.17.1. TigerBeetle and zempo pin 0.16.0 (TB `build.zig#L53-L57`), so their idioms need translating.
- **`zig build tidy` rejects the removed and deprecated APIs it can match by text** (the `deprecated` table in `tools/tidy.zig`). The rest of this list needs review. Add an entry to the table when a new one bites.
- **No `usingnamespace`, no `async` or `await` keywords.** Concurrency lives in `std.Io`: "there will not be async/await keywords in the language" (RN15).
- **Use the concrete `std.Io.Reader` and `Writer` with a caller-supplied buffer, and flush.** "the buffer is in the interface, not the implementation" and "don't forget to flush!" (RN15 Writergate). `GenericReader`, `AnyReader`, and `FixedBufferStream` are deleted. Use `.fixed(buf)` (RN16).
- **Format methods need `{f}`.** A bare `{}` on a type with `format` is a compile error (RN15).
- **`std.ArrayList` is unmanaged and `BoundedArray` is gone.** Initialize with `.empty`, pass the allocator per call, and use `initBuffer` plus `appendSliceBounded` for fixed buffers (RN15). `Thread.Pool`, `heap.ThreadSafeAllocator`, and the managed hash maps are removed (RN16).
- **All I/O takes an `Io`.** "anything that potentially blocks control flow or introduces nondeterminism" is owned by it, including clock and entropy (RN16). `main(init: std.process.Init)` supplies `gpa`, `io`, `arena`, and `environ_map`. Environment and args are no longer global (RN16).
- **`std.time.Timer` and `Instant` became `std.Io.Timestamp`** (RN16 Time).
- **Removed in 0.17:** `a ** b` (use `@splat`), `errdefer |err|`, `void{}`, `i0`, `@cImport` (use the translate-c package), and comparing against old optimize tags (now `.debug`, `.safe`, `.fast`, `.small`) (RN17).
- **Deprecated in 0.17:** `@intFromEnum` and `@enumFromInt` become `@backingInt` and `@fromBackingInt`, `std.fmt.allocPrint` becomes `gpa.print`, `DebugAllocator` becomes `SafeAllocator`, `std.builtin` becomes `std.lang`, and `StackFallbackAllocator` becomes `BufferFirstAllocator` (RN17).
- **Three 0.17 changes compile but change behavior.** `@hasDecl` sees only `pub` declarations, `containsAtLeastScalar` swapped its last two parameters, and `@bitCast` on arrays and vectors was redefined (RN17).
- **Build system:** `build.zig` runs in a separate configurer process. Avoid "cache poisoning" (`findProgram`) and prefer `dependOnFileContents` (RN17). `zig build -fincremental --watch` works for "most projects targeting x86_64-linux" (RN17). Loop vectorization is still disabled in LLVM 22 (RN17).
- **Fuzzer:** tests take `*std.testing.Smith` since 0.16, and multiprocess mode and crash dumps were added (RN16). 0.17 made "no changes … to the fuzzer itself" (RN17).

### Memory

- **Every API that allocates takes an `Allocator`, and a library never picks one.** "best to accept an Allocator as a parameter" (std langref, Choosing an Allocator). "Never use a global allocator" (fx `AGENTS.md:188`). The cell process picks its allocators, and the engine takes buffers.
- **Allocate up front and bound everything.** Buffers are sized at open, loops have a stated maximum, queues have a cap, and reaching a bound is a typed error. The cell's limits live in `Limits` in `src/cell/cell.zig`. "No memory may be dynamically allocated (or freed and reallocated) after initialization" ([TS L151-L156](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md#L151-L156)), and "static allocation is a forcing function to ensure that everything has a limit" (TB `docs/ARCHITECTURE.md#L189-L230`). TB enforces it with an allocator that can be switched off after init ([static_allocator.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/static_allocator.zig#L1-L3)). libxev advertises "Zero runtime allocations" (README L39).
- **The hot path allocates nothing.** A run allocates nothing after `init` except compiler scratch per compiled source. Keep it so.
- **Use an arena per request or turn** when a full static design is too strict (langref, fx `AGENTS.md:190`). The arena is lock-free and thread-safe since 0.16 (RN16).
- **Take caller buffers instead of guessing limits.** "Don't guess. Don't make that choice for the calling code. Accept a buffer as a slice" (RN15, Removal of BoundedArray).
- **Reserve first, then mutate infallibly.** `ensureUnusedCapacity`, then `errdefer comptime unreachable`, gives strong error safety, so a failure leaves state unchanged ([matklad, Reserve First](https://matklad.github.io/2025/08/16/reserve-first.html)).
- **Document ownership and lifetime on every returned pointer or slice** (langref, Lifetime and Ownership, fx `AGENTS.md:192`). Put `defer` and `errdefer` directly after the acquisition and group them visually (TS L440-L441).
- **Lay data out for the cache.** Use `MultiArrayList` ("memory savings if the struct … has padding", std `multi_array_list.zig:9-19`), 32-bit indices instead of pointers ([matklad, Newtype Index](https://matklad.github.io/2025/12/23/zig-newtype-index-pattern.html)), and comptime size asserts (TS L128-L134). Ghostty stores typed offsets into one contiguous page ([size.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/size.zig#L40-L46)). Kelley's talk adds out-of-band booleans and "encodings instead of polymorphism" ([Vimeo](https://vimeo.com/649009599), read through a third-party transcript).
- **Construct large structs in place through an out pointer** to avoid copies and stack growth (TS L381-L387).

### Errors

- **Separate three failure kinds.** Programmer bugs get `assert` or `unreachable`, expected operating errors get error unions, and unrecoverable environment errors get a fatal exit only in `main`. "Assertions detect programmer errors. Unlike operating errors, which are expected and which must be handled" (TS L104-L107). `fatal` is for when "stopping is the intended end response" ([vsr.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/vsr.zig#L715-L731)). A library returns the third kind to its host rather than exiting.
- **Never assert on bytes from outside the process.** `std.debug.assert` is optimized away in fast and small modes (std `debug.zig:427-440`). "Code must not depend on a safe-mode panic to validate data that production accepts" (fx `references/types-memory-errors.md`).
- **Assert densely.** Average two per function, split compound asserts, and assert both positive and negative space (TS L109-L113, L123, L136). TB keeps assertions on in production (TB `docs/internals/vopr.md`).
- **Use named error sets at public boundaries, never `anyerror`.** `anyerror` is allowed only in a vtable, marked `// tidy: vtable` on the same line. Error sets are codes for control flow, and detail goes through a diagnostics sink ([matklad, Error Codes for Control Flow](https://matklad.github.io/2025/11/06/error-codes-for-control-flow.html), [Diagnostics Factory](https://matklad.github.io/2026/02/16/diagnostics-factory.html)).
- **Propagate OOM in libraries.** Converting it to a crash is an application decision (fx `references/types-memory-errors.md`). Bun does this with `bun.handleOom` (`src/CLAUDE.md` at tag bun-v1.3.14).
- **Ship ReleaseSafe where failure cost is high.** fx builds its N-API addon `.safe` (`build.zig:448`), and zempo ships ReleaseSafe (`docs/COMPILE-TIMES.md`). `zembed-cell` benchmarks and ships ReleaseSafe.

### Comptime

- **Prefer concrete types and vtables at boundaries.** The old generic writer was "poisoning structs that contain them and forcing all functions to be generic" (RN15). The `Io` vtable has "the upside of reducing code bloat" ([Loris Cro](https://kristoff.it/blog/zig-new-async-io)).
- **Count instantiations.** "Each distinct instantiation can increase compile time and binary size" (fx `references/types-memory-errors.md`). Share one parser or writer across types instead of generating one per type, as fx does for JSON and sorting (`AGENTS.md:202-204`). TB's copyhound lists functions by monomorphized size ([copyhound.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/copyhound.zig#L1-L28)).
- **Use comptime for design checks.** Assert sizes, alignment, and constant relationships (TS L128-L134, GH `src/terminal/page.zig#L163-L171`), and reject wrong build configurations with `@compileError` (fx `src/wasm_core_main.zig:28-32`).
- **Keep metaprogramming simple.** Zig has no declaration-site checking of comptime code ([matklad, Things Zig comptime Won't Do](https://matklad.github.io/2025/04/19/things-zig-comptime-wont-do.html)). Do not force `inline` without a measurement (fx, same reference).

### I/O

- **Every API that blocks takes a `std.Io`,** as with `Allocator` (RN16, Loris Cro). Use `std.testing.io` in tests (std `testing.zig:24`).
- **Inject clock and randomness. Pure cores read neither.** zempo's tidy bans `std.Io.Clock`, `std.Io.Dir`, and `std.time.*` in simulated files (`src/tidy.zig:181-195`). fx's recovery module "performs no I/O, reads no clock, and never allocates" (`AGENTS.md`, Architecture). Our `tools/tidy.zig` enforces the same for `src/core`.
- **Propagate `error.Canceled`.** Only the requester may swallow it. Any other code calls `io.recancel()` (RN16 Cancelation).
- **Use `std.Io.Threaded`.** `Evented` is "work-in-progress, experimental" (RN16), and fx says it does not compile on 0.17.x (unverified).
- **Single-threaded builds have no task concurrency or cancelation** (RN16). `io.async` may call the function inline, so wasm code must be correct under that (RN16 Future).
- **Prefer one control thread with bounded queues.** Functions run to completion so preconditions stay true (TS L431-L433). fx's addon runs one native thread per runtime that never touches JS values (`sdk/NAPI.md`).

### Performance

- **Sketch first, then measure.** Do back-of-envelope sums over network, disk, memory, and CPU (TS L241-L243).
- **Batch, and push `for`s down and `if`s up** ([matklad](https://matklad.github.io/2023/11/15/push-ifs-up-and-fors-down.html), TS L254-L257).
- **Extract hot loops into standalone functions with primitive arguments** (TS L259-L262).
- **Use `@branchHint` sparingly on proven paths.** It must be the first statement in a branch (langref). Examples: GH `src/terminal/sgr.zig#L196`, TB `src/lsm/binary_search.zig#L110`.
- **Write SIMD as `@Vector` sized by `std.simd.suggestVectorLength`, with a scalar tail** ([GH stream.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/stream.zig#L1302-L1312)). Do not rely on auto-vectorization in 0.17 (RN17).
- **Benchmark release binaries on identical pre-generated inputs,** never in parallel (GH `src/benchmark/AGENTS.md`). fx gates PRs on a 2 ms startup budget (`CONTRIBUTING.md`, Check startup performance). zempo climbs cheap tiers before a full run and logs every result (`AGENTS.md:113`).

### Binary size

- **Treat ReleaseSmall as its own mode.** It disables safety and is "not simply a smaller ReleaseSafe" (fx `references/testing-build-size.md`).
- **Set module flags deliberately.** fx's wasm build uses `.optimize = .small, .single_threaded = true, .unwind_tables = .none, .error_tracing = false, .strip = true, .omit_frame_pointer = true` (`build.zig:401-415`). These are fields of `std.Build.Module` (std `Build/Module.zig:28-41`), and `link_gc_sections` is on `Step.Compile`. The `wasm` step in `build.zig` follows them.
- **Run `wasm-opt -Oz --strip-debug --strip-producers` on shipped wasm** (fx `sdk/scripts/optimize-wasm.mjs`).
- **Rely on lazy analysis and keep exports minimal.** "Zig will only include function calls and features that you actually use" (libxev README L62-L68). Ghostty exports only through explicit `@export` in one file (GH `src/terminal/c/AGENTS.md`). Ours are `src/zembed.zig` and `src/cell/wasm.zig`.
- **Commit byte budgets and fail CI on growth.** fx keeps them in `sdk/tests/package-size-budgets.json` and raises one "only for a change that has to grow the package" (`sdk/AGENTS.md`). Ours are in `bench/budgets.zon`.
- **Rank by section and symbol before editing source** (fx `references/testing-build-size.md`, TB copyhound).
- **Lower the wasm stack.** Ghostty uses 128 KB because it is "preallocated up front in Wasm linear memory" ([GhosttyLibVt.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/build/GhosttyLibVt.zig#L59-L73)).

### Build

- **GitHub Actions.** Separate YAML sections, jobs and steps with blank lines. Capitalize workflow, action and job display names. Give every step a one- to three-word label, such as `Clone repository` or `Check types`.
- **Zero dependencies in `build.zig.zon`.** Dependencies "inevitably lead to supply chain attacks, safety and performance risk, and slow install times" (TS L476-L493). fx's `.dependencies = .{}` matches. No other engine links into any build. The commit of a release alone pins its own C libraries there, each a lazy dependency that `tools/zigpins.zig` writes, so a build with `-Dbinding` fetches the one it links.
- **List every file a consumer's build reads in `.paths` of `build.zig.zon`.** The repository's own builds never notice a missing one. v0.38.1 shipped without `tools/pyimage.zig`, so a consumer could not build Python. Verify's `Package · Zig` job fetches the archive of the commit into `tests/package` and runs Python from it.
- **Tooling is Zig.** Write tools as `tools/*.zig` run by the build, not system tools (TS L476-L493, build system docs, Generating Files). A shell script is allowed only as a bootstrap before a Zig binary exists or as a thin wrapper with no logic.
- **Expose `standardTargetOptions` and `standardOptimizeOption`, and pass config through `b.addOptions()`** ([build system docs](https://ziglang.org/learn/build-system/)). "Libraries should not dictate the consumer's optimization mode" (fx `references/testing-build-size.md`).
- **Give each concern a named step.** TB has `check`, `test:unit`, `fuzz`, `vopr`, `ci`, and `test:fmt` (TB `build.zig#L152-L185`). ZLS has `check`. zempo has `tidy`. Ours are listed under **Commands**.
- **Split a large `build.zig` into `src/build/*.zig` structs** when it grows. Ghostty has about 40.
- **Keep the Debug build LLVM-free and libc-free** so incremental rebuilds take about 1 s (zempo `AGENTS.md:76`, `docs/COMPILE-TIMES.md`).

### Tests

- **Write no unit tests** (**Testing**). The integration tests are `jsdiff`, `jsmod`, `test262`, the examples, and the simulation. A test block that no test root reaches is silently absent (fx `references/testing-build-size.md`), so check that a fuzz target ran with `zig build test --summary all`.
- **Use `std.testing.allocator`.** It is a `SafeAllocator` and fails on leaks (std `testing.zig:20-21`).
- **Sweep allocation failure through a host,** such as the sim's injected failures on a cell (`Heap.inject`), or `checkAllAllocationFailures`. 0.17.1 fails every resize (`.resize_fail_index = 0`, std `testing.zig:1145-1163`), and 0.17.0 does not, per fx.
- **Fuzz every parser of untrusted bytes with `std.testing.fuzz` and a committed corpus.** fx keeps a registry and a nightly run (`CONTRIBUTING.md`, Fuzz a parser). fx reports that `--fuzz` prints failures but exits 0 on 0.17 (unverified).
- **Make determinism the basis of simulation testing.** "all non-deterministic parts of the system are stubbed out", and failures replay from seed plus commit (TB `docs/internals/vopr.md`). A new check needs "a mutation that it catches" (zempo `AGENTS.md:17`).
- **Use self-updating snapshot tests** through `SNAP_UPDATE=1` ([TB snaptest.zig](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/src/stdx/testing/snaptest.zig#L1-L40)). Review every update. A snapshot is not an oracle.
- **Run TSAN nightly** (`-Dsanitize-thread`, fx `CONTRIBUTING.md`) and Valgrind when C is linked (GH `HACKING.md`, Checking for Memory Leaks).
- **Use `--test-timeout`** to catch hung tests (RN16).

### C ABI

- **Use opaque handles for long-lived objects and `extern struct` with a leading `size` field for growable structs** (GH `src/terminal/c/AGENTS.md`). TB exports `tb_client_t` as an opaque `[4]u64` with comptime size asserts (TB `src/clients/c/tb_client_exports.zig#L11-L17`).
- **Return an integer result enum from every export,** with 0 for success and negatives for errors ([GH result.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/terminal/c/result.zig)). `_get` and `_set` return it even when currently infallible.
- **Validate enums from C in every build mode.** "Never guard the check with `std.debug.runtime_safety`" (GH `src/terminal/c/AGENTS.md`).
- **Let the embedder supply the allocator** through a C vtable with reserved slots, where a null argument selects the default ([GH allocator.zig](https://github.com/ghostty-org/ghostty/blob/5ebe501a63425b13d9952e8c54682c046386e5af/src/lib/allocator.zig#L47-L70)).
- **Freeze an ABI with committed goldens** once one ships. "Never update the goldens to get past a failure" (GH `src/terminal/c/AGENTS.md`).
- **For wasm with no OS needs, build `wasm32-freestanding`.** Use `entry = .disabled` and `rdynamic = true`, and export alloc and free helpers for JS (GH `GhosttyLibVt.zig`, `include/ghostty/vt/wasm.h`). fx uses `wasm32-wasi` with libc for a full agent (`build.zig:373-415`). WASI libc is replaced by zig libc in 0.18 (RN17).
- **For N-API, keep one small versioned surface.** fx registers through `napi_register_module_v1`, type-tags handles, uses finalizers, bounds every value before allocation, and returns numeric outcomes (`sdk/NAPI.md`). "Do not replace the tagged wrapped object with a numeric pointer".

### Style

- **Naming.** `camelCase` functions, `snake_case` variables, fields, and files, `PascalCase` types.
- **Keep `pub` minimal.** Mark a declaration `pub` only when another file uses it. Remember that `@hasDecl` sees only `pub` declarations.
- **Every module starts with a `//!` comment** that states its responsibility and its model and laws if it has a packet. Describe behavior in source comments without naming other libraries. Preserve license notices.
- **Comments state invariants and reasons,** not mechanics, and never mention plans, task ids, or earlier versions of the code.

### Sources

- **Confirmed from release notes or std source:** every item under Version, the 0.17.1 date, the `checkAllAllocationFailures` resize behavior, `testing.allocator` being a `SafeAllocator`, the `fuzz` signature, and the `Module` flag names.
- **From fx's skill only, not in the release notes read:** the 0.17.0 to 0.17.1 differences (the download page links only the 0.17.0 notes), `std.mem.print`, all of `std.fs` being deprecated, and `@memmove` replacing `copyForwards`.
- **Docs disagree:** the 0.17.1 langref still recommends `DebugAllocator`, while RN17 deprecates it.
- **Bun:** `main` is now Rust with zero `.zig` files. Its Zig rules are cited from tag `bun-v1.3.14` (`0d9b296a`). Its `#` private fields belong to Bun's Zig fork, not upstream.
- **Not sourced:** bloaty and tracy appear in none of the files read, and poop appears only as benchmark output in the release notes. zig.guide, Mach, River, http.zig, zap, zig-gamedev, and zig-clap were not consulted.
- **Revisions read:** tigerbeetle/tigerbeetle `a2a3c706`, ghostty-org/ghostty `5ebe501a`, oven-sh/bun `67d1f55f` plus tag `bun-v1.3.14`, mitchellh/libxev `451a2bc0`, zigtools/zls `37521c98`, vercel-labs/fx `1ed36ddd`, zempo `9b5e9a56`, and the Zig 0.17.1 tarball.

## Blood rules

The `blood` branch rewrites the Zig core in Blood under `blood/`. These rules come from Blood's own repository at tag `v0.0.26`: its docs, its agent skill, its standard library and its larger packages. They were read on 29 December 2026. An entry marked **probed** also ran on the pinned compiler on this branch. Explain any departure in the commit body.

Citation keys, all under [`anomalyco/blood` at `v0.0.26`](https://github.com/anomalyco/blood/tree/v0.0.26):

- **BA**: `AGENTS.md`. **ST**: `docs/style.md`. **INV**: `docs/invariants.md`. **TGT**: `docs/targets.md`.
- **LANG / TRAP / ERR**: `skills/blood/references/language.md`, `traps.md` and `errors.md`.
- **G:name**: `docs/guide/name.md`, which `blood guide name` prints.
- **#N**: an issue in that repository.

### Blood toolchain

- **Pin the fork, on 0.0.28.** Zembed builds with [`wevm/blood`](https://github.com/wevm/blood/tree/dev-wevm), branch `dev-wevm`: release 0.0.28 plus the fixes upstream has not shipped. `blood/tools/toolchain.sh` names the commit and installs it. The fork keeps the version number, so `toolchain: "0.0.28"` in `blood/workspace.blood` accepts the stock release too. Check that `blood --version` prints `wevm/blood` before a measurement.
- **A bump is its own change.** Blood is a pre-alpha without backward compatibility before 1.0 (BA). A bump runs `blood rewrite --to` for a new release, the oracle suites and the benchmarks. Drop the fork once a release holds every fix on it. Report Zig, stock Blood and the fork apart in a final comparison.
- **Install Clang 22 and `wasm-ld`.** Set `BLOOD_CC` and `BLOOD_WASM_LD`. Blood needs Clang 16 or later, and Zig 0.17.1 also uses LLVM 22, so both cores share one optimizer.
- **Run `blood check` and `blood lint` from `blood/`.** `blood test` checks only reached code (LANG, Tests). Run it for the inner loop and `check` for the gate (BA, Workflow).
- **Read signatures with `blood map --sig 'std.*word*'`.** Do not guess a `std` name. Run it in a small package, since it reads the whole workspace.
- **Compare CPU baselines.** Blood defaults to `x86-64-v3` (G:perf) and Zig releases use the baseline CPU. Benchmarks build both for one CPU and name it.

### Blood layout

```text
blood/workspace.blood   members and the compiler pin
blood/js/               the engine: values, heap, compiler, dispatch, builtins (pure)
blood/cell/             the run protocol and the cell on the engine (pure)
blood/files/            the volume, blocks and overlay (pure)
blood/pages/            the host's page mapping, commit and release, in C
blood/realm/            the realm image and locale files a program links, in C
blood/sh/               the shell and its utilities (pure)
blood/py/               the Python interpreter (pure)
blood/pyext/            the C API bridge of Python, in Blood and C, for builds with C extensions
blood/runtime/          the Runtime: tools, sessions, stores, journal
blood/capi/             the exports of include/zembed.h. Only it and `pyext` have an `@export`
blood/apps/             the programs: zembed-cell and the oracle tools
```

- **One package per layer.** A package root is flat, without `src/` (ST 2). `caps: []` on each pure package makes the compiler reject host access that `zig build tidy` rejects by text in Zig.
- **Folder is the namespace.** A Zig module with its own API, such as `regexp.zig`, becomes `blood/js/regexp/` in `namespace js.regexp`. This is Blood's stated target layout (ST 2). Split a large module into files of one concept each inside that folder.
- **Mirror the Zig file map.** Each Blood folder states the Zig file and revision it ports in a `//` comment above `namespace`. A reviewer must find the counterpart of each function by name.
- **Write the port by hand.** No script translates function bodies. Use owned structs, `Vec`, enums with payloads and typed indices, never a simulated Zig address space. A script may generate data tables. The JavaScript heap is one byte buffer because snapshots store that buffer.
- **Tests live in `foo_tests.blood`** beside `foo.blood`. [Blood tests and verification](#blood-tests-and-verification) says what each module needs.

### Blood naming

- **`UpperCamel` types and variants, `snake_case` functions and fields, `SCREAMING_SNAKE_CASE` constants** (ST 2). A Zig `camelCase` name keeps its words: `newError` becomes `new_error`.
- **The path is the first word.** Write `regexp.compile`, never `regexp.regexp_compile` (ST 1).
- **The verb predicts ownership.** `as_*` borrows, `to_*` copies, `into_*` consumes and `from_*` constructs (ST 4).
- **Write `pub` or `priv` on every item.** Bare items parse as public today and turn private later (BA, ST 2).
- **Fixed argument order.** Put a `mut` output last in `*_into` functions and first in `push_*` and `write_*` functions (ST 6).
- **No `get_` prefix, no `_opt` suffix and no 2-letter file prefixes** (ST 4, ST 2).

### Blood memory

- **The heap is a `Vec<u8>` addressed by `u32` offsets.** Read and write fields through typed accessors over `std.bytes.load_*_le` and `store_*_le_slice`. The cell layout stays byte for byte the Zig layout, so images and snapshots cross between the cores.
- **No `std.Unsafe` outside `capi` and `apps`.** Blood's repository allows none (BA, Zero `unsafe`). **Probed:** a property loop ran in 1.74 s on a bounds-checked `Vec<u8>` and in 1.96 to 2.11 s through `MutPtr`, 400 million steps on one orb.
- **`blood/pages`, `blood/realm` and `blood/pyext` are the libraries that declare `ffi`.** The C of `pages` maps the realm from the program's file, commits heap pages ahead of the top and releases them, and takes whole slices, so no caller needs `std.Unsafe`. The C of `realm` holds linked files. `pyext` is in builds with C extensions alone. Add no fourth one.
- **Link a large file with `#embed`, and lend it.** A Blood byte string costs about 170 bytes of compiler memory for each byte: the 36 MB Intl image needed over 6 GB. `realm.c` embeds each file as read-only data, and `realm.Linked.image { stored => ... }` lends it as a `[u8]` that cannot leave the block. The block may capture and call services, but it cannot `fail`, so it assigns a `Result`. Name such a file `*.inc`, since Blood's cache of compiled C watches it like a header.
- **Pure packages reach a system call through a service.** A library cannot `provide` an extern service (`provide it at the root`), so `js` sets `Vm.ask`, `cell` calls `cell.Host`, and the program's layer calls `pages.Sys`. A program that provides it declares `ffi: Ffi {}`.
- **Keep a buffer's unused pages untouched.** `Vec.filled` takes zeroed pages from the system only for a scalar zero, and fills a vector of structs. **Probed:** filling the VM's stack, frames and handlers touched 225 pages for each cell. Hold bits as `Vec<u64>`, or reserve with `with_capacity` and push.
- **Borrow an aligned constant as a view.** `@repr(C) @align(4096)` places a constant struct, and `let v: view T = CONST` keeps its address. `CONST.field` alone passes a copy at another address. Without `@repr(C)` the compiler reorders the fields.
- **Pass state down as `mut vm: Vm`.** There are no mutable globals (G:ffi, Exports). A handle that lives between C calls is a `std.hot.try_box_new_shared` box behind an opaque `u64`.
- **Copy scalars out before a mutation.** A live view blocks writes to its place (G:ownership, rule 4). Offsets are `Copy`, so read the offset, end the view, then write.
- **Borrow first, move second, clone last** (G:ownership, Clone ladder). `v.get(i)`, `Map.get`, `Vec.slice` and `Vec.filter` clone. Use `v[i]`, `get_view`, range slices and `retain`.
- **Never pass a field of a returned view to a call.** `f(vars.at(i).items)` copies the whole field, also with `[..]`. A copy per append took a 50,000-element shell array from 0.25 to 72 s. Pass the place, `vars.map.entries[i].value.items`, or bind the view with `let` first.
- **Keep the value a mutex guards small.** `with_mutex` moves the whole value out and back on each lock. The runtime's state took 1,328 bytes each way until its volume moved into a vector of one.
- **Claim a `std.hot` box with a `BoxKey` constant.** `try_box_take` and `try_box_put` each hash the type with BLAKE3, about 150 ns a call. `try_box_lease` with `std.hot.box_key<T>()` in a `const` compares a stored tag.
- **Run the whole benchmark before a port merges.** Tests and vectors compare results, not time, so they passed on that array.
- **Take `[T]`, `[u8]` or `str` parameters**, not `Vec<T>` (ST 1).
- **Reuse buffers with `clear()`** and reserve with `with_capacity`. Prove a hot path allocation-free with `@budget(max_heap_allocs: 0)` on a private test wrapper, since a budget stops inlining (G:perf).
- **Annotate string slices** as `let tail: view str = s[a..b]`. Without the annotation Blood builds an owned `str` (TRAP).
- **Guest text is bytes.** Keep JavaScript strings, file names and shell words as `[u8]`. A `str` slice traps on a split UTF-8 scalar (TRAP).

### Blood types and arithmetic

- **Refine with one-field structs.** `Value` is a `@repr(transparent)` struct over `u64`, so a number and a heap offset never mix.
- **`+`, `-`, `*` and shifts trap in every build mode** (LANG, Numbers). This matches Zig ReleaseSafe. Port `+%` as `wrapping_add` or put `@overflow(wrap)` on a function whose every operation wraps.
- **Port `@intCast` with its check.** `x.to_u32()` truncates without a trap (LANG, Numbers), while `@intCast` traps. Assert the range first, or keep `@truncate` semantics on purpose.
- **Port `@intFromFloat` with its check too.** Blood saturates and turns NaN into 0 (LANG, Numbers).
- **Write `@derive(Copy)` on enums and small structs**, up to 64 bytes (ST 1).
- **Match closed enums without `_ =>`** (ST 1), so a new opcode or class fails to compile until each site handles it.
- **Data goes in `const` arrays**, not `Vec` constants (ST 1).

### Blood errors

- **Declare `fails { Error }` with one enum per package** and variants that name the condition: `.NeedGc`, `.Throw` (ST 3). Zig error sets map to it one to one.
- **`fails` for errors, `Option` for absence, `Result` only for stored outcomes** (ST 1).
- **Never assert on bytes from outside the process.** An assert traps in every build. A C export returns 0 after a trap, and 0 is `ZEMBED_STATUS_OK`, so each export checks `blood_last_trap_code` (G:ffi).
- **Name each error in a `catch`.** End with `_ => ?` to pass on the rest (LANG, Failures).

### Known compiler bugs

These bugs are open on 0.0.26, and most pass `blood check`. Write the safe form always. Remove an entry when its issue closes and the pin moves.

| Issue | Never write | Write |
| --- | --- | --- |
| #917 | `f(v, g(mut v))` | bind `g(mut v)` to a `let` first |
| #1215 | `x += f(mut x)` | bind the call first |
| #3996, **probed** | `v[i] + f()?` | bind `v[i]` first, since a failure skips its bounds check |
| #5452, **probed** (now a false refusal) | `r?` on a `Result` in `try` or in a function that returns `Result` | `match` on the `Result` |
| #5652 | `?` in a closure with an inferred return type | a named function |
| #8228 | a write through `let .Some(v) = x else` | assign the field on the owner |
| #9078 | `fail` in a closure passed to an `@inline` function | return an `Option` |
| #9382 | a function with a package function's name | a distinct name |
| #9392 | mixed-width operands with the hinted `.to_u8()` | widen the narrow side |
| #2119 | a loop body that ends in a value | end the body with a statement |
| #1770 | `a <= 0.0 \|\| b <= 0.0` on guest numbers | two `if` statements, and canonical NaN |
| #4424 | `(x << a) >> b` on `u16` in wasm | widen to `u32` first |
| #717 | a local buffer whose address C keeps | `defer keep(v)` |
| #5180 | an operator on a refined type with its own `Eq` | call the named function |

- **Report a new miscompile with a minimal case.** Add it to this table with its workaround in the same commit. Blood asks for an issue before a workaround (BA, Ledgers).

### Blood performance

- **Profile first.** Use `blood profile ENTRY --lines`, then `--prove` for the bounds checks left (G:perf).
- **Dispatch with `while true { match op { .. } }`.** Tail calls have no constant-stack guarantee (TRAP).
- **Split a hot path from its slow path.** Mark the small one `@inline` and the other `@cold`. Never put both on one function (G:perf).
- **Port first, tune second.** Match the Zig interpreter's fuel, pauses, heap and snapshots before a redesign. Land each tuning step as its own commit with its own measurement, and report the faithful port and the tuned one apart.
- **Credit a design to the design.** On a test kernel, decoded and fused instructions ran at 0.69 and 0.70 times Zig ReleaseSafe. The same design in Zig ran at 0.55 and 0.50, so it does not show that Blood is faster.
- **Read bytecode through plain checked slices.** A small interpreter kernel on Blood `dev` 45b62828a ran at 1.13 and 1.21 times Zig ReleaseSafe with unchecked reads. Zig with the same checks ran at 1.08 and 1.21. `Ptr.read_at` was slower, at 1.17 and 1.29, and eight-byte loads were within noise.
- **Do not work around the shared dispatch jump.** `while true { match op }` compiles to one indirect jump. Editing the compiler's output to give each opcode its own jump reached 1.03 and 1.06 on that kernel, so the fix belongs in Blood.
- **Build a Wasm module with `blood/tools/wasm/build.sh KIND OUT`.** KIND is `cell`, `cell-ts`, `core`, `core-sh` or `core-py`. It turns off the paths of `blood/js/features.blood` that the Zig module leaves out (`cellWasm` and `coreWasm` in `build.zig`). It compiles with `--opt z --strip-blame --lto full` and packs the data as Zig's build does. `--opt z` honors `@inline(always)`, which would cost the cell 350 KB, so the script builds a copy of the tree with `@inline` in its place.
- **`blood/tools/wasm/link.zig` is the linker of both modules.** Blood asks it for the program after LTO, and it edits the LLVM IR and optimizes the program a second time. Its header states each edit and why, and `self.ll` holds the minimal cases that its self-test runs.
- **Give the shell one pair of layers.** A service compiles its callers again for each pair of layers that `provide` nests, and `sdk` nested `files.Host` and `shell.Commands` in three ways. One pair, `Journaled` and `Called`, took `core-sh` from 4,362,808 to 3,103,188 bytes. Run `blood/tools/wasm/build.sh` with `ZEMBED_RAW` and look for a function name that repeats.
- **Sort through `files.sort_by`, and hash through `files.sha1` and `files.crc32`.** std's stable sort is 5 KB of Wasm for each comparison, and its hashes unroll. `files.SPEED` selects std in native builds and small loops in a Wasm module.
- **Add a function to `hot` in `link.zig` when a Wasm profile names it or a small accessor it calls.** It still compiles for size, and inlines the accessors in `leaves`. `loop` compiles for speed and holds the dispatch loops alone.
- **`blood/tools/wasm/pool.zig` runs last.** It keeps repeated constants in globals, which `wasm-opt` would fold back.
- **Compare a Wasm module with the Zig one through `blood/tools/wasm/lockstep.mjs EXPECTED ACTUAL`.** It checks replies, waiting lists, snapshots, and thaws across the two modules.
- **Do not use LLVM 22's `experimental-mv` ABI.** It reads the second result of a call before the call when the first result is used to its right. The fork returns a pair through Wasm globals instead.
- **Build Linux programs for `x86_64-unknown-linux-musl`.** Zembed's Zig programs are static too. An empty static program started in 0.11 ms with 155 KB resident, against 0.59 ms and 1,564 KB with glibc and 0.17 ms and 428 KB in Zig.
- **Link `zembed-cell` in the order of its calls.** `BLOOD_CC=$PWD/tools/order/clang` puts the functions of `blood/tools/order/functions.txt` first. The kernel maps text in 64 KB windows, so one cell held 1,760 KB of the text without the order and 676 KB with it. The mark `*` in the list keeps a function compiled for speed, and the rest compiles for size, which took the program from 3,126,600 to 2,752,488 bytes. A stale list costs pages, and a hot function without its mark loses its vector loops, so record the list after a change to a hot path with `blood/tools/order/order.zig`. A line in `blood/tools/order/natives.js` covers natives that the bench never calls. `--strip-blame` drops the source location that a trap prints, 259,864 bytes, and keeps the check. To find the location, run the same input on a build without the flag.
- **Measure copies on musl.** Its `memcpy` ran 2.6 to 6.7 times slower than Zig's, and it frees blocks of about 8 KB and up slowly (#9187). Reuse large buffers.
- **Keep `u64` indexes in loops.** `u32` indexes ran 15% to 33% slower in two of three loops.
- **Take one local view of the bytecode.** Repeated `s.byte(i)` on an owned `str` checks where the text lives each time (G:perf).
- **Write SIMD with `std.simd` and a scalar tail** (G:perf). Put the three-line `Kernel`, `Reference` and `Test` comment above a tuned kernel (ST 1).
- **Compare release builds on one machine, in alternating runs.** Zig ReleaseSafe is the rival, since both keep their checks.

### Blood targets

- **Record the images with Blood alone.** `blood/tools/images.sh realm IMAGE` and `images.sh python` write what `blood/realm` and `blood/pylib` link, through `blood/apps/jsimage` and `blood/apps/pyimage`. Neither runs the Zig engine. The realm files equal those of `zig build realm`, and the Python image that of `tools/pyimage.zig`. After a change to an image, compare them: `ZEMBED_REALM_DIR=DIR` keeps the recorded files.
- **`blood/tools/release.sh TARGET OUT` builds the core library of each target**: the six Rust targets, the four Swift ones, both musl ones and wasm32. `--emit staticlib` covers Linux alone here: it refuses Windows and Intel Macs, and runs a Mac's `/usr/bin/ld` for the rest (TGT, #354, #4565).
- **Leave an interpreter out with `ZEMBED_INTERPRETERS=none` or `sh`**, as `-Dcore-interpreters` does for the Zig library. `blood/tools/without/apply.sh` puts a stand-in in place of the package `shell` or `python` in a copy of the tree. Its `AVAILABLE` is false, so the runtime refuses the tool. A new name that `sdk` calls in either package goes into its stand-in too.
- **`blood/tools/cell.sh TARGET OUT` builds the cell a release ships** for both Linux and both macOS targets. The macOS link runs `ld64.lld` against Zig's list of libSystem's symbols. Blood waits with `os_sync_wait_on_address`, so the cell needs macOS 14.4, and it names 15.0, as Zig's does.
- **A wasm32 library takes its memory from the program that links it.** Blood's allocator and Rust's both claim the memory above `__heap_base`. `link.zig` sends Blood's calls to `blood/capi/heap.inc.h`, which calls the program's `zembed_block_alloc`, as the Zig core does.
- **Link C extensions with `ZEMBED_PY_EXT=DIR`**, as `-Dpy-ext=DIR` does for Zig. `release.sh` takes it for a Linux library, and `wasm/build.sh` for the npm module `core-py`. `blood/tools/pyext/apply.sh` prepares the copy of the tree: `zig build blood-pyext` compiles `blood/pyext/c` with the C of `src/python/capi`, and the copy names the extensions in `python/features.blood`. The tree itself names none, so each hook in `python` folds to nothing and `Vm.ext` is an array of no items, as Zig's field is `void`. Guard each use of `Vm.ext` with `EXTENSIONS`.
- **Test C extensions with `blood/tools/pyext/test.sh`.** The packages `pyext` and `apps/py_ext` link C, so only such a copy has them in its workspace. `test.sh -k TEXT` runs the tests whose name holds TEXT, and `repo mutate specs/python/001-c-api/tla/blood.mutations.json` plants the bridge's bugs. Without `-k` the script also follows the protocol model on the real bridge. A new step of the model needs a function in `blood/pyext/model/_capi_model`. `apps/py_ext` is the twin of `pyprobe cases` for a comparison with Zig.
- **C and Blood never hold the machine at once.** `pyext.serve` puts the machine in a `std.hot` box while C runs, and each `px_` export takes it for one step and calls no C. So C calls back at any depth, and `longjmp` crosses no Blood frame. A C call is a question of the run loop (`python/ext.blood`), not a call from the interpreter.
- **Archive the final link for the rest.** `blood/tools/link/clang` stands in for the compiler of `--emit cdylib` and writes the objects to an archive. release.sh then renames each symbol that `include/zembed.h` lacks, since `--rt-prefix` acts on the link that the archive replaces.
- **Remove `.drectve` from Blood's COFF objects.** It exports each `@export` by its old name and asks for the shared C library, which a program with a static one must not link.
- **Build Apple objects with `--lto off`.** `--release` leaves LLVM 22 bitcode in them, which Apple's linker does not read.
- **Compile a C source of an Apple target with Zig's Darwin headers.** For a Mac, Blood names no SDK here, so Clang read this system's `/usr/include`, failed on `<stdint.h>`, and the archive lacked `blood/pages/pages.c`. `ZEMBED_HEADERS` names them.
- **Call one Blood function of a package whose C a Wasm module needs.** Blood 0.0.26 leaves the C out when the program uses only the package's service, so `blood/capi` calls `pages.serves()`.
- **Blood calls `os_sync_wait_on_address`, new in macOS 14.4 and iOS 17.4.** `blood/capi/wait.c` supplies it, so the libraries keep the minimum versions of the Zig ones.
- **Set `BLOOD_CPU=generic` in a release.** The default is `x86-64-v3` or `armv8.2-a`, which an older processor stops on.
- **Set `--rt-prefix zembed`.** Two Blood static libraries in one program otherwise share symbols (G:ffi).
- **Call `__wasm_call_ctors()` once** before any other export of a wasm module (G:ffi).

### Blood tests and verification

Every ported module ships its own proof in Blood's test runner and `pkg/verify`, beside the Zig oracle. A module without its row below does not merge.

| Module kind | Needs |
| --- | --- |
| Pure function or codec (numbers, dates, LZ, regular expressions, JSON) | `verify.property` for its laws, `verify.compare` against a slow reference, and recorded Zig vectors |
| Data structure (heap cells, property tables, volume) | a `verify` walk of random operations against a simple model, with the structure's own check after each step |
| Protocol with a TLA+ packet in `specs/` | the packet as a `Model`, explored to `.Proved`, with `conform` on the shipped `step` |
| Collector and snapshots | seeded properties: a collection keeps the reachable graph, and a write then a read returns the same state |
| Interpreter | one test per opcode group, and a run in slices against a run in one piece |

- **Use the built-in runner.** Write `test "..."` blocks in `foo_tests.blood` and run `blood test` from `blood/`. This departs from the ban on unit tests in [Testing](#testing), at jxom's request, for code under `blood/` only. The ban still covers Zig and the bindings.
- **Test the contract.** State a law, a boundary or a recorded answer through the module's public functions. Never assert call order or private layout that the format does not fix.
- **Keep `verify` out of the product.** It is a `test_deps` entry, which a release build never links (`blood guide packages`).
- **Model a protocol with `verify.spec<M, S, A>(model)`.** Only `.Proved` counts as model-checked. `.Bounded` and `.Sampled` are evidence, not proofs (`pkg/verify/README.md`). State the bounds.
- **Drive the shipped `step`, not a copy.** `conform` replays each edge of the model on the real code, as `tests/labs` does for Zig.
- **Match the TLA+ state count.** A model that finds another count than TLC differs from the spec.
- **Plant a bug in each check.** `verify.breaks(..).assert_caught()` requires the check to fail on a wrong implementation. A model repeats each recorded mutation of its packet.
- **Pin a found failure.** Pass its `bt1_` token through `regress:`, so the shrunk case runs on every later test.
- **Fuzz each parser of outside bytes.** Take `(seed: u64, mut t: std.Tape)` and run `blood test --fuzz`. Snapshots, images, JSON, source text and block files are outside bytes.
- **Run the memory and arithmetic checks.** Run each module's tests with `blood test --release --guard` and `--asan` before it lands.
- **State contracts with `requires` and `ensures`** on functions whose misuse corrupts the heap, such as cell allocation and span arithmetic. They are runtime checks (LANG, Types), so keep them off the interpreter's fast path and use `assert` there.
- **Budget the hot paths.** `@budget(max_heap_allocs: 0)` on a private test wrapper fails a build that starts to allocate (G:perf).
- **Blood has no whole-program proof.** The Lean proofs in `specs/` cover their models, and a test, a property or a fuzz run covers only what it ran. Say which one backs a claim.

### The Zig oracle

- **The Zig core stays unchanged on this branch.** A difference is a bug in the port until ECMA-262, a recorded reply or a pinned upstream shows that Zig is wrong. Then fix both.
- **Every existing suite runs against both cores.** Never weaken a test, a limit, a budget or a benchmark to make the Blood core pass.
- **Compare more than output.** Compare the outcome, the error text, the fuel spent, the heap top and the snapshot bytes. Fuel and offsets show a wrong port before its output does.
- **Port whole functions in order.** Keep the allocation order and the points that spend fuel, since both reach snapshots.
- **Land slices.** Each commit passes `blood check` and the oracle cases it claims, and names what still runs on Zig.
- **Replay the Zig engine's own run.** `blood/tools/replay/record.zig` stands in for the cell under an unchanged Zig driver and writes each operation with its result to descriptor 3. `conform --replay` runs the same operations on Blood and compares the state, report, fuel, heap top, collections and snapshot hash.
- **Clone test262 at the revision in `oracle.lock`** into `vendor/test262`, which Git ignores. One runner selects the tests for both engines, and `exec -a` makes it start Blood workers.

```sh
# Build the Blood program that runs every suite below, and the Zig drivers that record.
(cd blood && blood build apps/conform --release --target x86_64-unknown-linux-musl -o /tmp/conform)
zig build recorders

# test262: Zig, then Blood through the same runner. Add --all for the tests the active set skips.
zig build test262 -Dtest262=vendor/test262
T=$(ls -t .zig-cache/o/*/test262 | head -1)
(exec -a /tmp/conform "$T" vendor/test262 tests/test262/zembed-failures.txt)

# Module graphs.
zig build jsmod
/tmp/conform --jsmod tests/js/modules.txt

# JavaScript cases and typed cells, which take any program that speaks the cell's protocol.
(cd blood && BLOOD_CC=$PWD/tools/order/clang blood build apps/zembed_cell --release --strip-blame --target x86_64-unknown-linux-musl -o /tmp/cell)
zig build jsdiff wasm wasm-ts
J=$(ls -t .zig-cache/o/*/jsdiff | head -1)
"$J" /tmp/cell tests/js --departures tests/js/departures.txt
W=zig-out/bin/zembed-cell
node --no-warnings tests/migration/typescript.mjs /tmp/cell $W.wasm $W-ts.wasm
node --no-warnings tests/lib/run.mjs esnext /tmp/cell $W.wasm

# The simulation: FIRST and COUNT seeds. Odd seeds run tests/js, and without it each seed
# generates a program, so the second replay runs 1,000 of them.
zig build sim -Dsim-only=zembed
zig-out/bin/record-sim 0 400 3>&1 >/dev/null | /tmp/conform --replay
R=$PWD/zig-out/bin/record-sim
(cd "$(mktemp -d)" && "$R" 0 1000 3>&1 >/dev/null | /tmp/conform --replay)

# Thawed forgeries: the fuzz target's corpus, then seeds.
zig build fuzz-thaw
zig-out/bin/record-thaw 3>&1 >/dev/null | /tmp/conform --replay
zig-out/bin/record-forge 0 3000 3>&1 >/dev/null | /tmp/conform --replay

# Type erasure: the fuzz target's corpus, token sequences, and the programs of `type-parity`.
zig build fuzz-typescript type-parity
zig-out/bin/record-types 3>&1 >/dev/null | /tmp/conform --replay
zig-out/bin/record-syntax 0 20000 3>&1 >/dev/null | /tmp/conform --replay
printf '#!/bin/sh\nexec "$PWD/zig-out/bin/record-pairs" 3>>/tmp/pairs.bin\n' > /tmp/pairs && chmod +x /tmp/pairs
node tests/migration/parity.mjs /tmp/pairs 0 4096 && /tmp/conform --replay < /tmp/pairs.bin

# Python: the 820 cases of tests/python on both engines, against CPython's goldens and each other.
# IMAGE holds what tools/pyimage.zig records, as build.zig passes it to the python module.
(cd blood && blood build apps/py_probe --release --target x86_64-unknown-linux-musl -o /tmp/py-blood)
zig build-exe -OReleaseSafe -femit-bin=/tmp/py-zig --dep python -Mroot=blood/tools/pyprobe/pyprobe.zig \
  --dep python_image --dep python_capi -Mpython=src/python/root.zig -Mpython_image=$IMAGE/image.zig \
  -Mpython_capi=$IMAGE/capi.zig
python3 blood/tools/pyprobe/conform.py /tmp/py-zig /tmp/py-blood

# CPython's own tests. LIB is RustPython's Lib at the commit in `oracle.lock`. The runner serves files,
# clocks and entropy to the engine, and each directory keeps every test's result and each module's fuel.
# Directory times are the host's own, so test_tarfile's messages and the fuel of about ten modules move
# between two runs of one engine.
zig build test:python:regrtest -Dpyregr-lib=$LIB -Dpyregr-out=/tmp/regr-zig
zig build test:python:regrtest -Dpyregr-lib=$LIB -Dpyregr-out=/tmp/regr-blood -Dpyregr-engine=/tmp/conform
diff -r /tmp/regr-zig /tmp/regr-blood

# Drawn inputs of `fuzz-python`: 1,000 for each of the seeds 0 to 99, then the same for `run` and `lzma`.
python3 blood/tools/pyprobe/fuzz.py /tmp/py-zig /tmp/py-blood compile 1000 0 99

# All schedules of `sim-durability` and `sim-budget`, over the C library of each engine.
zig build core --prefix /tmp/core
blood/tools/release.sh x86_64-unknown-linux-gnu /tmp/core/blood.a
cc -shared -o /tmp/zig.so -Wl,--whole-archive /tmp/core/lib/libzembedcore.a -Wl,--no-whole-archive
cc -shared -o /tmp/blood.so -Wl,--whole-archive /tmp/core/blood.a -Wl,--no-whole-archive -lm -lpthread
for engine in zig blood; do
  python3 blood/tools/pyprobe/sims.py /tmp/$engine.so durability 0 129 --trace > /tmp/$engine.sim
  python3 blood/tools/pyprobe/sims.py /tmp/$engine.so budget 0 90 --trace >> /tmp/$engine.sim
done
diff /tmp/zig.sim /tmp/blood.sim
```

### Checks that run without Zig

- **`tools/reference.sh [reference|recorders]` builds the frozen Zig engine**, release v0.46.1, in `~/.cache/zembed-reference` and prints the folder of its programs. Never change that engine. A second run builds nothing.
- **`tests/replay` holds recordings of that engine.** `conform --replay` compares the Blood engine with them. The change that first alters fuel, the spec version or the heap's layout on purpose replaces the files it reaches.
- **`python3 tools/tables.py --check` compares ten generated Blood tables with their sources.** Run it without `--check` after a source changes. A new native adds its line to `blood/tools/pylib/natives.txt`.
- **A change to the engine's representation needs a new `LAYOUT`.** Append its pair in `js/engine/layout_tests.blood`, and never edit a pair that shipped.
- **Set a cell's threshold through `vm.set_collect_after`.** A direct write to `collect_after` leaves `leave_after` stale.
- **A loaded machine times out slow test262 files.** Run them alone with `conform --test ROOT NAME --all` before reading a timeout as a failure.
- **Run checks with `repo run GROUP`.** Without a name it lists the groups, and `--show` prints their commands. Add a group as one line of `blood/apps/repo/groups.blood`.
- **Add a shared code, name or bound to `src/abi/contract.blood`, then run `repo abi`.** Until the Zig tree goes, `contract.zon` needs the same edit. `repo run tidy` fails on a stale table.
- **Plant bugs with `repo mutate TABLE [--only ID]`.** A mutant that does not build is a miss.
- **`repo tlc JAVA JAR [--full] [-j N] [CONFIG...]` checks the TLA+ models.** When a Blood model's state count moves, update `COUNTS` in `blood/apps/repo/tlc.blood`.
- **Name a law's Blood test as `blood:FILE#NAME` or `schedule:NAME`.** `repo trace` requires a bug to run each.
- **The Blood tables of planted bugs** are `specs/*/*/tla/blood.mutations.json`, `specs/javascript/018-cells/dst/blood.mutations.json` and `tests/sim/blood/*.mutations.json`, and `repo run mutate` runs them all. A check that starts with a path is a program run from the root. `refused` holds the compiler's error for a bug that the types rule out. On a machine with build slots, hold one slot for a whole run, or a wait counts against a mutant's time limit.
- **`blood/tools/pyprobe/sims.sh durability|budget FIRST COUNT` runs the schedules** on this tree's C library, with a `node` image of its own. Exit 3 means it did not build.
- **`blood/tools/host.sh KIND` builds what a host links**, once per hash of the sources, into `blood-out/KEY`: `lib TARGET|host IMAGE`, `core core|core-sh|core-py IMAGE`, `cell host|wasm|wasm-ts IMAGE`, `swift [TARGET...]`. Almost any edit under `blood/` rebuilds all of it, and only the newest KEY stays.
- **Name prebuilt programs by variable.** `ZEMBED_CORE_WASM` names a folder of the 18 modules for `bindings/ts/scripts/wasm.ts`, `ZEMBED_ZIG_HOSTS` prebuilt Zig hosts, and `ZEMBED_LIB_DIR` the crate's libraries.
- **A program under `blood/apps` that uses the shell or Python names it in its `package.blood`**, which `without/apply.sh` reads.
- **A loop that retakes the runtime's mutex calls `Runtime.let_stop` first**, since the mutex does not queue its waiters.
- **Run Swift on Linux** with `blood/tools/host.sh swift`, then `swift test -Xswiftc -use-ld=lld -Xlinker -L/usr/lib/x86_64-linux-gnu`.
- **Measure speed with `bench`.** `bench/programs.sh DIR cells|wasm|shells|python` builds the programs, `bench compare --zembed NEW --baseline OLD --rounds 15` fails when a row takes over 20% more, and `bench sizes NAME=PATH...` checks files against `bench/budgets.txt`.
- **Record the link order after a compiler bump or a hot path change.** A stale list costs up to 0.4 MiB per process. Keep the old marks: 81 new ones added 43 KB and no speed.
- **Linux starts a child's peak memory at its parent's peak.** Start measured programs through `bench usage`.
- **Measure coverage with `blood/tools/coverage.sh`.** `build` and `sdk` make programs with line tables, `workers` and `trace` run them under kcov 43, and `merge` joins the reports for `corpus coverage OUT blood/sdk/=91 blood/=79`. `sdk` leaves its image selected, so run `images.sh realm esnext` afterwards.
- **`test_pivot_number_of_levels_larger_than_int32_warns[False]` depends on when the guest collects.** It fills the 32 MiB C heap on both engines, so a change to guest allocation can flip it.

```sh
# Each program, built once: conform, js_sim, corpus and repo.
for app in conform js_sim corpus repo; do (cd blood && blood build apps/$app --release -o /tmp/$app); done

# JavaScript: drawn cells, forged snapshots, type erasure and the fuel model.
/tmp/js_sim sim 0 400
/tmp/js_sim thaw 0 1000
/tmp/js_sim types 0 5000
/tmp/js_sim fuel $LEAN $FUEL_LEAN

# test262, the recorded replies and the Intl cases. $NODE_CELL links the node-intl image.
/tmp/conform suite vendor/test262 tests/test262/zembed-failures.txt
/tmp/conform jsdiff $CELL tests/js --departures tests/js/departures.txt
/tmp/conform intl $NODE_CELL tests/intl

# Each release's checkpoints. ZEMBED_CHECKPOINTS_WRITE=1 writes a new version's files.
(cd blood && blood test sdk/release_tests.blood)

# The shell and Python corpora, and CPython's tests. Flags: --only P,.. --jobs N --shard K/N --update.
/tmp/corpus shell tests/shell
/tmp/corpus python tests/python
/tmp/corpus regrtest tests/python/regrtest $LIB --shard 0/20 --out /tmp/regr-blood
/tmp/corpus gen script 1 20
```

## Host APIs

- **One release.** Release publishes all three SDKs from the commits since the last tag, on each push to `main` that passes Verify and on dispatch (see [CI](#ci)). Write imperative subjects for the generated release notes. Mark a breaking change with `!` before the colon, as in `feat(cell)!: remove an option`. This bumps the minor version and resets the patch. Other releases bump the patch. Only the tag carries the version commit.
- **One table.** Add a shared code, name or bound to `src/abi/contract.zon`, then run `zig build abi`. Never write one by hand in an SDK. `zig build tidy` fails on a stale table.
- **One contract.** Mirror the Zig, TypeScript, Rust and Swift APIs in the same change. Match defaults, limits, status codes, events, errors and snapshot behavior. Use each language's casing. Document language constraints in both affected modules and the commit body.
- **Tool names.** Use established Unix command names (`sh`, `grep`) and Node or Bun API names (`fs`, `readFile`, `readdir`). Match the name to the behavior. Reserve implementation names such as `bash` and `node` for compatible implementations.
- **Registration.** Register tools through `tools` and define custom actions with `tool()`. Guests call `tools.name.action()`.
- **Swift.** `bindings/swift` drives the runtime core through its C ABI (`include/zembed.h`, `src/abi`). `zig build swift` builds `Zembed.xcframework` with the image `-Dlib` selects, since a Swift package cannot pass features to a binary target. Each release uploads the default image's xcframework, and the tagged root `Package.swift` names its URL and checksum.
- **Zig.** `bindings/zig` is the Zig SDK over the C ABI, whose [rules](bindings/zig/AGENTS.md) are its own. `-Dbinding` makes the root package's module `sdk` this binding.
- **One engine.** Keep execution, fuel, snapshot validation and call state in Zig. Never dispatch an outstanding call again on restore.
- **The C ABI is the source of truth.** Every rule an SDK applies lives behind `include/zembed.h`. This covers validation, defaults, derived values, refusals, error mapping and cached state.
- **Bindings are thin.** A binding builds and parses the wire JSON and maps statuses to its error type. It also bridges host callbacks and offers language types such as `Decodable` or serde inputs.
- **No logic in one SDK.** If a binding needs a check or a value the core lacks, add it to the core and the contract first. Then call it from every SDK in the same change.
- **Parity means parity with the core.** Compare each SDK with the C ABI, not with another SDK. A gap in one SDK is a missing call, never a copy of another SDK's logic. Close it in the same change: the contract's `missing` list records old gaps and never covers new work, and a Swift change runs `swift test` on a Mac satellite.
- **Reply order.** When a host checkpoints queued results, save their delivery order and cursor with the cell. Sorting by call ID can change the winner of `Promise.race` and the next tool call, even when every call receives the right value.
- **Wide waits.** Keep a drain in issue order without a scan, shift or full report per answer. Check growth from 1,000 to 10,000 calls in FIFO, reverse and shuffled order through every SDK. Measure bridge bytes in `test-abi` as well as elapsed time in `test:sdk:conformance`.
- **Shared conformance.** Ship each new or changed runtime primitive with shared success and failure cases in the same change. Extend [the SDK suite](tests/sdk/parity.ts) across TypeScript, Zig, Rust and Swift. The Swift worker runs only where `ZEMBED_SWIFT_PARITY` names it, as the Swift CI job does. Exercise each affected public path. Manual settlement does not test automatic dispatch.
- **One comparison.** Use identical sources, limits and host replies. Compare each stop, output, pending call, stored value and host effect. At a limit, check both sides of the boundary and which effects never ran. Explain each normalization. Test snapshot transfer across hosts, not just round trips on one host.
- **Examples.** Pair each shared feature with runnable examples in `examples/`, `bindings/ts/examples/`, `bindings/rust/examples/` and `bindings/swift/Examples/`. Show the call through `Runtime` in the feature's guide under `site/src/content`, not in the README. Copy whole lines from the examples.
- **Uphill.** Apply the language rules in `.agents/uphill/rules.md` to their own bindings. Run `npx --yes uphill@0.0.15` from the root with Bun, Cargo, Clippy and rustfmt available. The TypeScript pack reads the Git index. The Rust pack requires a root Cargo workspace with `bindings/rust` as a member.

```sh
# Check shared execution cases and all nine snapshot paths from the repository root.
zig build test:sdk:conformance
```

## Testing

- **Test every observable behavior change.** Add or extend a test that fails on the old behavior and passes on the new. Prefer an end-to-end test through a real host. Use an integration test through a public API for a narrower contract. Unit tests are banned.
- **Record the evidence.** For changes other than bug fixes, an existing test suffices if the commit names it and records the failure it caught. If behavior stays the same, explain why in the commit instead of adding a test.
- **Test schedules and invariants.** Use deterministic simulations of real cells for races and fault schedules. Use TLA+ to model-check bounded protocols and Lean to prove claims across all inputs. Keep conformance labs and fuzz targets. Every planted bug must still fail an integration test.
- **Keep SDK tests beside their modules.** Zig uses `src/sdk/<module>.test.zig` under `root.test.zig`, and Rust uses `src/<module>.test.rs` as `[[test]]` crates. Each imports only the public module, so these stay integration tests. This departs from the Rust pack's `tests/` rule to match TypeScript's layout.
- **Hold the coverage floors.** `test:zig:coverage` requires 91% of `src/sdk` lines and 79% of `src` lines under kcov. `test:rust:e2e` requires 91% of Rust lines, regions and functions. Raise a floor when tests reach more code.
- **Put each behavior in the corpus that reaches it.** A behavior of a cell is a case in `tests/js` with its replies in the `.out` file beside it. A case that djs settles has djs's output as `//=` lines. A module graph is a case in `tests/js/modules.txt`. A race between fuel, snapshots, and collections is a sim property.
- **No fakes of our own code.** Tests drive the real engine, the real cell, and real child processes, against recorded output.
- **Waits are bounded.** jsdiff fails a case still waiting after 64 rounds, and test262 fails a test after 200 million units of fuel or 20 s.
- **Swarm and stress, not one tuned default.** The sim draws its fault settings per seed. Keep adding draws (heap size, slice, collection points, failure rate) rather than fixing one configuration.

## Size and speed

- `bench/budgets.zon` holds the byte budgets of `zembed-cell` and `zembed-cell.wasm`, measured on Linux x86_64. `zig build budget` checks them in `verify`.
- `zig build cell-metrics` measures startup, CPU workloads, memory, nested calls, snapshots, and wasm size on the engine, djs, and ibex. Uphill scores it, and `bench/README.md` holds the latest table.
- After `uphill --compare HEAD`, run `jq -e -f bench/regressions.jq .uphill/report.json`. A slowdown in one workload can pass `--require-targets` when the p90 stays below its target.
- Raise a budget only for a change that has to grow, with the bench table and the cause (a per-function profile for wasm) in the commit body.
- Benchmarks measure ReleaseSafe stripped builds, as shipped. Run baseline and candidate on the same machine, in alternating runs, with nothing else running. Orb timings vary by 20% or more.
- Never claim a size or speed advantage over another engine without a matched row for both.

## Abstractions

- **Start concrete, extract later.** Wait for three concrete uses before a general helper unless a hard boundary already exists.
- **Inline arguments.** In code and examples, inline single-use values and write options directly at every call site. Share the resource, not a `config` object. Write `Runtime.create({ store, tools: [javascript()] })` and `Runtime.restore({ store, tools: [javascript()] })`.
- **Prefer duplication over the wrong abstraction.** An abstraction that needs a flag or a mode per call site is the wrong one. Inline it.
- **One authoritative copy.** Limits, texts, schemas, and constants live in one place and everything else derives from them.
- **No wrapper that only renames.** A new layer must narrow a capability or add a contract.
- **Optimize for change, not DRYness.**

## Prose

These rules govern Markdown, code comments, doc comments, error messages, commits, and pull requests.

### Voice

- No semicolons and no em dashes in prose. `zig build tidy` checks `AGENTS.md`, `README.md`, `CHANGELOG.md`, `bench/README.md`, and `specs/`. Inline code and code blocks are exempt.
- Use plain technical words.
- Write about the code, not the reader. No second person.
- Describe behavior in technical terms, not by the experience it produces. Prefer precise verbs (returns, sends, rejects, emits, throws) over conversational ones (hands, gets, gives, tells, knows).
- State invariants and reasons the code cannot show. Leave out justification the code already makes plain.
- Write numbers with their units and their source: "768,216 bytes, `zig build budget`".
- Do not document planned behavior as if it exists. Say "lands in M<n>".

### Sentences

Apply its writing rules, not its dictionary.

- Use the short, common word: "use", "start", "before", "about", not "utilize", "commence", "prior to", "approximately". Technical names are always valid.
- Use one word for one thing, and give each word one meaning. Do not switch synonyms for variety. The terms here are runtime, engine, realm, cell, host, run, slice, fuel, snapshot, packet, law, and oracle.
- Keep an instruction to 20 words or fewer and a description to 25. Give one instruction per sentence.
- Put a condition before the instruction it controls: "If Java is missing, run `tools/ci/install.sh` first."
- Use the active voice. Use the passive only when the agent is unknown or not important.
- Use simple tenses. No progressive or perfect form as the main verb.
- Stack at most three nouns, except in a technical name. Keep "the", "a", and "this".
- Vary how sentences start, but keep each one simple.

### Documents

- Headings use sentence case. Headings in `AGENTS.md` are short labels. No questions or gerunds.
- **Specs.** Follow `specs/template.md`. Define observable behavior independently of test cases. Turn downstream requirements into runtime or tool contracts without naming or linking the consuming harness.
- **Research.** Link the chapter's `research/README.md` under `### Research` in its references. Open the paper with the design problem, the alternatives and why one fits. Explain its tradeoffs and what would change the recommendation. Keep guarantees in the spec.
- **Research diagrams.** Open each research paper and supporting study with a concrete ASCII diagram after the problem statement. In the paper, trace one example through the design before `## Evidence`. In a study, show the experiment and its control. Label the decision, what changes and the observable result. Distinguish proposals and rejected paths from current behavior.
- **Diagram review.** Use a `text` fence, spaces and at most 76 columns. Read the diagram without the surrounding prose. Check arrow alignment, values and outcomes against the cited source.
- **Evidence.** Put sources, experiments and measurements under `## Evidence` at the end of the paper. Link longer studies in `research/evidence/` from that section. Cite primary sources and revisions. Include the workload, controls, results, limits and reproduction steps. Distinguish prototypes from SDK behavior.
- **README.** It holds only Overview, Quick Prompt, Usage (one example per SDK), Installation and Tools. Each tool gets one example and a `Guides:` line of links. Every other feature, guide, recipe, recovery flow, manual-cell loop or second example goes in the manual under `site/src/content`, and the README at most links it. Moving a section out of the README is the fix, never adding a heading. `zig build tidy` rejects any other section or a second example per tool.
- **Tools.** Show each tool inline in the README with one example. Mark future tools as planned in the table and in each placeholder snippet.
- **Usage examples.** Each TypeScript example must stand alone. Include imports, `await using runtime = await Runtime.create({ ... })` with inline options and the tool call. Copy each `zig` block verbatim from a program in `examples/`.
- Keep a paragraph to one topic. In a record, at most six sentences. In a guide or README, two or three sentences and at most 50 words.
- Use bullets for enumerable content, tables for comparisons and mappings, and a numbered list for steps. Start each item of a list of topics with a bold label.
- Check facts against the code. Update docs and doc comments in the same change as the behavior. Run each available example and check placeholders against their specs.
- Comment the step each README example illustrates. Start other code blocks with a comment, except JSON and diagrams.

### Manual examples

These rules govern the code blocks in `site/src/content`. Shiki highlights them at build time in the page's colors (`site/src/Highlight.ts`).

**Treat the manual as the Louvre and each example as its Mona Lisa.** The manual hangs in public, and visitors should adore what they see. The prose is the walk through the gallery: it shows what Zembed offers and leads from one piece to the next. The examples are the masterpieces. Polish each one until nothing can be added or removed, and never hang an unfinished piece.

- **Gallery walk.** Open each chapter with what it offers in one or two sentences. Introduce each example with a bold title and one sentence on what to watch for. Follow it with one sentence on the result.
- **Masterpiece.** Give each example one idea and a task a real application performs, such as a price lookup, a file edit or a restored call. Use real names, never `foo`, `x` or `test`. Show the result with one print or one assertion, not a chain of checks.
- **Composition.** The three tabs show the same task in the same order, with the same names where each language allows. The highlighted lines are the subject of the piece.
- **Inline tools.** Define each tool inside the runtime creator: `Runtime.create({ tools: [tool({ ... })] })`, `.tools = &.{sdk.tool(.{ ... })}` and `Runtime::with_tool(runtime::tool(...))`. Never bind a tool to its own const first. Zig action functions and context structs stay outside, since the language needs them.
- **No dangling consts.** Write a value that is used once at its use: `runtime.js.exec('text(6 * 7)')`, not `const source = 'text(6 * 7)'` followed by `exec(source)`. Bind a name only for a value used twice, a result the example reads, or state a closure captures.

- **Tabs.** Give each example adjacent `ts`, `zig`, `rust` and `swift` fences. Only an SDK's own page shows one language.
- **Concise.** Show only what the example teaches. Leave out checks, helpers and options it does not need. Keep each tab under about 40 lines.
- **Spacing.** Separate setup, the call and the result with one blank line each. Keep related lines together, without a blank line after every statement.
- **Format.** Run `pnpm format` in `site/`. It formats `ts` with oxfmt, `zig` with `zig fmt` and `rust` with rustfmt, and leaves `swift` as written, in the manual at 68 columns and in the root `README.md` at 100. `pnpm check:format` fails on an unformatted example.
- **Output.** Follow every print with its exact output as a trailing comment, such as `console.log(result.output) // [{ type: 'text', text: '42' }]`. Copy the value from a run. Put it on the next line when it passes 68 columns.
- **Highlight.** Mark the lines the example teaches with `// [!code highlight]`, or `// [!code highlight:N]` on its own line for the next N lines. A range covers the whole statement, through its closing bracket. Mark one name with `// [!code word:name]`. Highlight a few lines per tab, never the whole example. Never place a notation inside a string, a template literal or a Zig `\\` line.
- **Comments.** Open each tab with one comment that states the step. Add a comment inside only for a fact the code cannot show. Never repeat what a line says.
- **Run each tab.** Every tab compiles and prints the output the prose states. Copied code and served Markdown drop the notations (`Manual.plain`).

## Commits

- **Subject lines are conventional commits** in the form `type(scope): summary`: `feat(cell): thaw a snapshot on wasm`.
- **The type is one of** `feat`, `fix`, `refactor`, `perf`, `test`, `docs`, `build`, `ci`, or `chore`.
- **The scope is optional and names the area:** `engine`, `cell`, `cellrun`, `sim`, `spec`, `bench`, `tools`, or `agents`. Leave it out when a change spans several.
- **The summary is an imperative in lowercase,** with no trailing period.
- **The body says what changed and the evidence,** in a few wrapped lines, and stands alone for a reader who has not seen the thread.
- **State the change, not the reason,** in the codebase's identifiers.
- **A `fix:` commit adds or edits a test source:** a case in `tests/js`, a sim seed or property, or a planted bug.
- **Push small commits to `main`,** one logical change each. Verify runs the fast gates on each push, and Nightly runs the rest.
- **Address every open automated review comment before merging, for up to five rounds.** Codex comments on a pull request's lines. A lower Uphill score or a Socket alert counts as a comment too. Fix each problem, or reply with the reason it stays. A round is one push and the reviews it brings. After the fifth round, merge and list what remains open in a comment.
- **Merge without waiting for a review that has not arrived.** Whoever merged the pull request still handles its late comments, in a follow-up pull request. A follow-up continues the same count of rounds.
- **Never commit generated output:** `zig-out/`, `.zig-cache/`, `vendor/test262/`, or `/tmp` graphs.

### Release notes

- **Commit body.** Put `Release example:` on its own line before each triple-backtick block. The planner copies only marked blocks into the changelog and GitHub release. Keep them in the final commit when squashing.
- **New features.** Show each feature with a minimal call in the language of the example. Copy it from a working example.
- **Breaking changes.** For each `!` change, show the migration in a `diff` block or label the old and new calls `Before` and `After` inside one block.
- **Preview.** Run `pnpm --dir bindings/ts release:plan` after committing. Check that each example appears under the right bullet.

````text
feat(cell): add JavaScript sessions

Release example:
```ts
const session = os.js.session.create()
```

refactor(cell)!: rename run to exec

Release example:
```diff
-const result = await runtime.run({ source })
+const result = await runtime.exec({ source })
```
````

## Host safety

- Fix a red Verify or Nightly run on `main` before anything else.
- Never kill processes by pattern. Kill the pid you started.
- Keep scratch files and TLC metadata in `/tmp`, never in the tree.

## Learned facts

- **ReleaseSafe fills undefined stack buffers.** Zig 0.17.1 wrote 4 KiB of `0xaa` on every `Volume.apply`, even for absolute paths. Check the generated code before putting a large scratch array on a hot path.
- **ReleaseSafe fills every `alloc` and `free` too.** The shell's 32 MiB scratch cost 12 ms and 32 MiB of RSS per run, and each utility call wrote 7 MiB. Reserve a large buffer with `rawAlloc`, as `interp.reserve` does.
- **ReleaseSafe also fills on `dupe`, `create`, `free` and `clearRetainingCapacity`.** The parser's root list of 100,000 commands paid three fills of 7 MB each in psh-true, and a 64 KB stderr buffer per utility call filled 50 MB in subst-paths. Copy with `rawAlloc` and `@memcpy`, free with `rawFree`, and set `items.len = 0`. An `init:` block with runtime safety off does not help: the assignment of `undefined` fills the variable outside the block, as `syntax.scan` still does. An early return that skips the buffer is reliable.
- **The realm occupies part of the guest heap.** Check the smallest `Runtime` heap with `cargo test --features node --test runtime machine`. The Node image alone exceeds 1 MiB, which suffices for the default image.
- **A closure can outlive its source slot.** Reusing `sources[2]` across turns leaves `Function.prototype.toString` with offsets into unrelated text. Keep the source on the heap with the script's code.
- **`jsdiff` hashes comments too.** After a comment edit, recompute the first 16 SHA-256 digits over the source that `caseOf` joins. Keep the recorded replies intact.
- **An array in the test262 host inherits the test's setters.** Two Promise cases install a throwing setter on `Array.prototype[0]`. The host keeps output in a string so `$DONE` can report success without a call to that setter.

- **Embedded JavaScript comments can change the realm image.** Function offsets enter the heap, and snapshots check the base image hash. To check compatibility, thaw a snapshot from the previous binary in the new one.
- **A fleet can outgrow the `/proc/self/maps` scan buffer.** Each cell adds mappings. Cache the executable's image offset and parse only complete lines. Measure PSS, since RSS counts each mapping of the same pages.
- **The lab and mutate steps read TLC graphs from `/tmp/zembed-graph-<config>.dot`.** They depend on the dump step in `build.zig`, so run them through `zig build`, not by hand, unless you pass the same graph.
- **`tools/mutate.zig` patches a copy and sets `ZEMBED_MUTANT`.** The `tests/labs/<packet>_check.sh` wrappers check that copy, so a mutation that does not apply exactly once is an error, not a pass.
- **`zig build` caches its configuration without the environment.** A changed `WASM_OPT` or `TLA2TOOLS_JAR` has no effect until the command line changes, so CI passes `-Dwasm-opt=` and `-Dtla2tools=`. `ZC_SCENARIO_UPDATE=1` wrote no golden until the command line changed.
- **std zeroes a 256 KiB thread-local signal stack in every thread.** `std.options.signal_stack_size` reserves it for the segfault handler, and TLS setup clears the whole area, so each thread costs 256 KB of RSS unless the root sets it to null, as `zembed-cell` does.
- **Zig numbers errors per compilation.** A native core compiles the SDK, the shell and Python as three units (`src/abi/unit.zig`), and in ReleaseSafe the same error got 1 in one unit and 13 in another. Naming the errors first in each root changed nothing. No Zig error crosses between units: volume calls carry an error as a code, and the shell's host writes through writers of its own unit.
- **`@min` with a comptime bound narrows its result type.** `@min(n, 128 << 10)` is a `u18`, so a later `size << 3` drops the top bits without a safety check. Give the result an explicit width (`const size: usize = @min(...)`) before shifting it, as `writeZstd` in `src/host/net.zig` does.
- **The sim check scripts build the engine by hand.** `tests/sim/zembed_check.sh` call `zig build-exe` with one `-M` per module, so a module the engine or the hand newly imports goes into each script too. Without `cells`, the control build exited 3 and `mutate` printed `the unpatched src/engine.zig does not pass its own checks`.
- **A mutant that does not compile fails its check like a caught one.** Sim check scripts exit 3 when the build fails, and `tools/mutate.zig` counts that as missed.
- **`zig build --fuzz` exits 0 when a fuzz test fails.** It prints `failed with error.X` and saves the input to `.zig-cache/f/crash`, so a script that runs it checks the output, not the exit code. A planted bug in `a parser` was found in 1,090 runs and the command still exited 0.
- **The fuzzer searches only the first fuzz test in a test binary.** A binary with three fuzz tests ran 958,507 inputs on the first and none on the others, so `zig build fuzz` builds one binary per test with a name filter.
- **Use `Smith.bytes` for byte-oriented corpora.** Zig 0.17.1 reads eight corpus bytes for `Smith.value(u8)`. A three-byte seed selected the default branch and missed a damaged authentication tag in `tests/sdk/store_fuzz.zig`.
- **A comptime-built slice returned from a function reads as undefined at runtime.** `corpusEntry` in `a parser` returns a pointer to a `comptime` array instead, so each corpus entry holds its bytes.
- **A run step that inherits stdio holds the build runner's stderr lock until it exits.** A `has_side_effects` run with default stdio inherits it (`lib/compiler/Maker/Step/Run.zig`), so every check in `verify` ran one at a time, and Linux CI took 66 minutes. `parallel` in `build.zig` pipes stderr instead, which the runner prints when the step ends after a `failed command:` line, even on success.
- **`zig build`'s `-j` slots hold run steps that wait.** Replay, the scenarios, and the SDK tests sleep on fixtures and child processes, and each holds a slot, so compiles queue behind them. Zig 0.17.1 runs at most one step fewer than the machine has cores by default (`std.Io.Threaded`), and `verify -j8` took 173 s where the default took 343 s on 4 cores.
- **Parallel lab walks can exhaust an 8 GB orb.** Two journal mutants walking `journal-cells-lab` at once got the build killed by the kernel's OOM killer. A lab's `rss` in `build.zig` sets `max_rss` on its walks and mutants, which the build runner reserves before it starts them. Zig 0.17.1 reads a run step's peak RSS before it waits on the child, so it never checks the claim, and the claim only schedules.
- **TLC writes a `_TTrace_` spec beside the module for every violation.** Rows of one spec that run at once share its directory and a file name made of the second, so `tools/tlc.zig` passes `-noGenerateSpecTE`.
- **Each type `std.json` parses or writes is its own code in a wasm module.** A typed parse of Gemini's nested server message added 8.5 KB to `a wasm module`, a `std.json.Value` parse 18 KB more, and two identical anonymous structs count twice. Writers of fixed shapes print with `std.json.fmt` for the strings, and a long text written twice, as `a ++ b`, is stored twice.
- **`mutate` passes where `mutants` fails.** `zig build mutate` requires each code mutation to fail the lab, and `zig build mutants` requires its integration `check`. A change that moved a scenario off the mutated line passed `mutate` and failed `mutants (queue)` on main, so a change to a packet runs both.
- **A jsdiff case that redeclares a binding of its file's header runs on neither engine.** Both report the same SyntaxError, which jsdiff counts as a match, so `primitive-conversion-natives` passed with its fix removed until its `p` became `pv`. A new case is checked to end with status 1 on zembed.
- **Run one `zig build test262` at a time per machine.** Two runs share `/tmp/zembed-test262` and can pair one worker's results with another worker's test names.
- **A new case in `tests/js` shifts the schedules of later cases.** Run `zig build mutate -Dpackets=sim-zembed` after a corpus edit. Force critical schedules in the sim, as `retryFuel` does for a collection during a match.
- **A day of builds fills an orb's 64 GB disk.** The main checkout's `.zig-cache` reached 31 GB, and the compiler then failed with `DWARF TODO: 'NoSpaceLeft'`, which reads like a compiler bug. Check `df -h /` when a build fails that way, and clear old `.zig-cache/o` entries.
- **A zembed collection keeps what its count no longer covers.** Shrinking an array lowered its length and left the removed values in its elements cell, and a Map delete left a hole that no insert reused, so both pinned memory until `gc.zig` cleared array tails and compacted sparse collections. Code that lowers a count past live values leaves them to the collector.
- **Lean prints deprecation warnings, and the proofs step fails on any output.** Lean 4.36.0 deprecated `if_pos` and `if_neg`, so `Fuel.lean` uses `ite_eq_left` and `ite_eq_right`. Pin Lean in `tools/ci/install.sh` and fix warnings in the same change as a bump.
- **A Debug zembed sim runs 400 seeds in 4 minutes, and a ReleaseSafe one in 79 s with its build.** The `sim` step builds ReleaseSafe whatever the command line's mode. `tests/sim/zembed_check.sh` builds the image tool Debug and the sim ReleaseSafe: its clean run took 85 s, against 205 s with a Debug sim.
- **A lookahead that fails keeps its diagnostic unless it calls `Parser.forget`.** The first diagnostic wins, so a skip that misread `/\d/` as an escape reported its error in place of the real one.
- **kcov reads only LLVM line tables and does not follow `exec`.** A self-hosted Debug binary produced an empty report, so the SDK suites set `use_llvm`. test262 workers run under their own kcov, and `tools/test262.zig` merges their reports.
- **Recorded replies came through glibc's libm.** quickjs-ng called the platform's libm, and glibc's `cbrt`, `atan`, `asin`, and `acos` are not correctly rounded, so jsdiff allows 1 ulp in a case whose every `Math.` call is one of them. The engine's fdlibm computes the same on every platform, so jsdiff runs on macOS too.
- **An array literal assigned to its own operand reads the new values.** `reps = .{ dist, reps[0], reps[1], reps[2] }` wrote `reps[0]` before it read it, so the LZMA decoder diverged from the stream at the first rep match. Copy the old value first, as `src/lzma.zig` does.
- **A Debug build tool runs its ReleaseSafe imports unoptimized.** `jsimage` compiled in 2 s and recorded the Node and Intl image in 77 s. As a ReleaseSafe tool it compiled in 58 s and recorded in 13 s. Half the Debug time went to the compressed image's suffix search, so a small ReleaseSafe `jsencode` now writes it.
- **`Io.Mutex` does not queue its waiters.** A script that released and retook the owner's lock between slices kept `revoke` waiting 2.0 s, until its loan of 2,500,000,000 fuel ran out. `Shared.stopping` lets a waiting revocation or close in, and any loop that retakes a contended lock needs the same.
- **SwiftPM does not relink after `zig build swift`.** It tracks Swift sources, not the xcframework's `libzembedcore.a`, so an example kept the old core and reported `unsupported` after a rebuild. Remove `bindings/swift/.build/<triple>/debug/<product>` or run `swift package clean` after rebuilding the core.
- **Wasm C++ with exceptions needs the feature in the target, not only in the flags.** Zig passes its own `-mcpu` after a C source's flags, so `-mcpu=...+exception_handling` in the flags lost to `baseline+simd128`, and clang exited with code 70 on a cleanup pad. `src/build/capi.zig` compiles C for a target with the wasm features added.
- **A macOS target always adds Darwin's libc headers.** Clang's `__has_include` then finds them, so libc++ took `<sys/_types/_mbstate_t.h>` and `<mach/mach_time.h>` from Darwin. The C runtime drops the platform macros, provides the probed headers and skips `chrono.cpp`. A `-MD` file also lists every header `__has_include_next` probed, so check real includes with `-H`.
- **Zig's lib holds only part of musl.** Zig 0.17.1 replaced musl's string routines, `qsort`, `strtol` and most of `src/math` with Zig code in `lib/c` and compiler-rt, which exports them under their C names only for musl and wasi targets. The C runtime writes the gaps in `src/python/capi/rt`.
