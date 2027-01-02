# AGENTS.md

Follow the [Uphill rules](.agents/uphill/rules.md), which `uphill rules --write` rewrites from each metric's `description`: @.agents/uphill/rules.md

Zembed is one embeddable runtime for agents. A `Runtime` holds JavaScript, a shell, Python, files, network and the application's own tools, and every language reaches the same ones. Permissions and limits are features of that runtime. A hand is a machine that runs commands for the agent. A tool can send it any command. Under `spawn`, the harness also receives each command the runtime lacks or `hostCommands` lists, and can run it on a hand. The standalone engine does no I/O and takes every buffer from its host. The [machine overview](specs/core/000-overview/) separates the SDK from proposed contracts.

The core is Blood, in `src/`. The Zig, TypeScript, Rust and Swift SDKs in `bindings/` reach it through the C library or the Wasm modules. The first engine was Zig. Release v0.46.1 is its last, and a `.zig` path in a Blood comment or a spec names a file of that release.

> **Keep lessons with their subject.** Update this file for workflow corrections and conventions in the same change. Put hard-won tool and environment facts in **Learned facts**. Keep design research with the [specs](#documents).

## Commands

Install the compiler with `tools/toolchain.sh` and the other tools with `tools/ci/install.sh DIR --llvm`, which prints their paths. Add `--tla` for TLC and `--lean` for the proofs. Run everything from the root.

```sh
# Build the runner of the checks once, then list its groups.
tools/images.sh empty
blood build src/apps/repo --release -o ~/.local/bin/repo
repo run                                  # every group with what it does
repo run --show GROUP                     # the commands of a group
repo run GROUP... -- ARGUMENTS            # arguments go to a group that takes them

# The inner loop: one package, then the gate.
blood test src/shell -k "TEXT"            # the tests whose name holds TEXT
blood check && blood lint                 # the whole workspace
repo run tidy trace                       # style, tables, stale planted bugs, laws

# Images and what hosts link. Git ignores these files.
tools/images.sh realm esnext              # the realm image of src/realm: esnext, web or node, with -intl
tools/images.sh python                    # the standard library image of src/pylib
tools/host.sh cell host esnext            # zembed-cell, and prints its path
tools/host.sh lib host esnext             # libzembedcore.a
tools/host.sh core core-py esnext         # a Wasm module for the TypeScript SDK

# Corpora and simulations.
repo run test:js:cells                    # tests/js against its recorded replies, and the module graphs
repo run test:js -- --only built-ins/Map  # test262 at its pin
repo run test:shell:conformance -- --only oils/
repo run test:python:conformance -- --only basics/
repo run sim                              # the gate seeds
repo run sim:js -- 1234 1                 # one seed

# Planted bugs, models and proofs.
repo run mutate -- --shard 0/45
repo mutate specs/core/008-mounts/tla/mutations.json --only ID
TLA2TOOLS_JAR=$JAR repo run spec
LEAN=$LEAN repo run proofs proofs:fuel

# Bindings, sizes and speed.
repo run test:binding test:rust test:ts test:sdk
repo run budget                           # shipped sizes against bench/budgets.txt
repo run bench:release                    # speed against release v0.46.1
```

- A group fails, never skips, when a tool is missing.
- **Run the tests of the features a change touches, then push to `main`.** Skip the rest of the suite. Run the narrow Nightly checks in [CI](#ci) before pushing.
- **Write the tests.** Every behavior change adds or edits a test, and every new check plants a bug that it catches.
- **Add a group as one line of `src/apps/repo/groups.blood`.** Workflows only call groups, so each CI job runs on any machine.

## CI

Four workflows split the checks, and `site.yml` deploys the manual.

| Workflow | Trigger | Runs |
| --- | --- | --- |
| Verify (`verify.yml`) | each push to `main` or `blood`, and each pull request | style, laws, `blood check`, every Blood test with the committed checkpoints of each release, a sample of each corpus, the Zig binding with its examples and package, TypeScript lint and types, Rust, Swift tests, and one round of each benchmark |
| Nightly (`nightly.yml`) | daily at 15:41 UTC, and dispatch | everything else: the whole corpora, coverage, recordings of v0.46.1, simulations, size budgets, the TypeScript suites and SDK parity on the shipped core modules, macOS, Swift parity and iOS, models, proofs, planted bugs, fuzzing, regrtest, numpy and pandas tests, and metrics |
| Release (`release.yml`) | Verify passing on a push to `main`, and dispatch | the SDK assets of the commit that passed, then the tag, npm, the GitHub release and crates.io |
| Test262 (`test262.yml`) | daily at 06:17 UTC, and dispatch | the suite at upstream's head, and a pull request that moves the pin |

Each Verify job stays under 10 minutes, and every Nightly and Release job under 7, which `timeout-minutes` enforces. A job that outgrows its budget splits into shards or one suite per job, named `Area · part` with one-based shard numbers. Jobs share outputs of `tools/host.sh` as artifacts through `.github/actions/build` and `outputs`.

- **Release publishes each push to `main` that passes Verify.** Nightly does not gate a release. A dispatch releases a commit only once Verify passed on it and `main` holds it. Pushes close together release once, with every commit since the last tag.
- **Finish an unfinished release with a new dispatch on the tag's parent commit.** A rerun of failed jobs reuses the old plan, which names the commit before the tag, so its publish step builds a second release commit and fails on the existing tag. `gh workflow run release.yml -R wevm/zembed -f ref=$(git rev-parse vX.Y.Z^)` resumes from the tag.
- **npm's trusted publisher names `release.yml`.** npm checks the file name of the top-level workflow, not the called one. A move of `npm publish` to another top-level workflow needs the same change on npmjs.com, or the publish fails with `ENEEDAUTH`.
- **Before pushing, run the narrow Nightly checks for the touched area.** Run one named group or prefix from the table below, never a whole suite.
- **After pushing, subscribe to the next Nightly run.** Fix any failure the commit caused before other work.
- **At the start of work, check the latest Nightly.** If it is red, find the commit that broke it, then fix or report it first.

```sh
# Check the latest Nightly, and dispatch a release or a dry run of one.
gh run list -R wevm/zembed -w Nightly -L 1
gh workflow run release.yml -R wevm/zembed -f ref=main
gh workflow run release.yml -R wevm/zembed -f ref=main -f dry-run=true
```

A dry run builds and checks every asset without tagging or publishing, and runs on a commit without a passing Verify.

This table also says where the tests of a change belong. `TABLE` is a table of planted bugs, listed under [Proof packets](#proof-packets).

| Change | Narrow check before pushing | Evidence to record |
| --- | --- | --- |
| The engine (`src/js`, `builtins.js`, `modules.js`) | `blood test src/js`, `repo run test:js:cells`, `test:js -- --only built-ins/RegExp` for the touched area, `sim:js -- 0 400`, `test:js:replay` | cases and seeds run, sizes |
| Promises, modules or the run protocol | `repo mutate TABLE` of `011-promises`, `012-modules` or `018-cells`, and `repo tlc` | TLC rows, states, bugs caught |
| Snapshots and images | `sim:js`, `fuzz -- 0 1000`, `repo run checkpoints` | inputs searched, failures |
| The cell (`src/cell`) | `repo run test:hosts test:js:cells` | the command and its output |
| The shell (`src/shell`) | `test:shell:conformance -- --only oils/` for the touched suite, `sim:shell -- 0:200`, `sim:inspect -- 0:2000` | cases passing, seeds run |
| Python (`src/python`) | `test:python:conformance -- --only basics/`, `test:python:regrtest -- --only test_json` | cases passing |
| Python's C API (`src/pyext`) | `tools/pyext/test.sh`, `repo run test:capi` | cases passing |
| Files and the store (`src/files`, `src/sdk`) | `blood test src/files src/sdk`, `sim:store -- 0:200`, `repo mutate TABLE` of `008-mounts` | seeds run |
| Intl (`src/intl`, `src/lib/intl`) | `test:js -- --only intl402/NumberFormat`, `test:intl-parity`, and the Swift parity run on a Mac | cases passing, sizes |
| Host APIs or bindings | `test:binding`, `test:ts:e2e`, `test:rust:e2e`, `test:sdk:conformance`, and `swift test` on a Mac | shared cases and any host difference |
| The TypeScript compiler | `test:ts:parity -- 0 10000` | programs compared |
| A parser of outside bytes | `blood test PACKAGE --fuzz 60s` | inputs searched |
| A module or binary that can grow | `repo run budget` | the sizes and their cause |
| Speed | `bench compare`, as in [Size and speed](#size-and-speed) | the table of `bench` |
| A Uphill metric or pin | `uphill rules --write`, then `uphill check` | the generated diff |

## Declaring work ready

Do not say the work is ready, done, or complete until every item holds:

1. The change adds or edits the tests that cover it, Verify passes on the pushed commit, and the next Nightly passes.
2. Every new check has a planted bug, in a table that `repo run mutate` reads or recorded in the commit body.
3. The commit body records what the change establishes, the commands, the numbers, and answers to the review questions below.
4. Any difference from an oracle is stated in the code that makes it, in the commit body, and, for a recorded reply, in `tests/js/departures.txt`.
5. Sizes still meet `bench/budgets.txt`, or the commit body explains why a budget moved.
6. `tests/test262/zembed-failures.txt` changes only for intended changes.
7. A user-facing feature has an example in each SDK, which its suite runs, and a section in its guide under `site/src/content`. It changes the README only when it adds a tool (see [Documents](#documents)).

Answer these review questions in the commit body in one line each:

- **Best practice.** Which rule below, or which pattern in djs or a leading engine, does this follow? Where it departs, why.
- **Best approach.** Which alternative was considered and why it lost.
- **Scales.** What grows with sources, heap bytes, jobs, or modules, and what bounds it.

## Adding a feature

Answer these in order before writing code. If one has no answer yet, write the contract first.

1. **Which layer owns it?** Semantics go in the engine, the run protocol in `cell.cellrun`, tools and grants in `sdk`. See **Layers**.
2. **Which oracle owns the behavior?** ECMA-262 first, then djs, then the recorded replies. Cite upstream paths and revisions in the commit body.
3. **Is it stateful across host calls?** A protocol the host drives step by step needs a proof packet before it is wired in.
4. **What bounds it?** Name the buffer, the cap, or the loop maximum, and the outcome when it is reached.
5. **Does it change the image, the snapshot or the heap's layout?** Bump `IMAGE_VERSION` or append a `LAYOUT` pair, and say so in the commit body.
6. **Does it differ from an oracle?** State the difference and its reason in the comment above `namespace` first.
7. **How will it be proved?** Pick the rows of the table above and the bug you will plant.

## Oracles

Each upstream is pinned in `oracle.lock` and has one job. `tools/oracle.sh NAME` fetches one.

- **ECMA-262 and test262** decide semantics. `repo run test:js` runs djs's active set of test262, and Test262's workflow moves the pin.
- **djs** (`earendil-works/djs` `21eda41a`, MIT or Apache-2.0, `src/LICENSE-djs`) owns the engine's design: NaN-boxed values, a relocatable heap of 32-bit offsets, fuel, snapshots, and the builtins' structure. Its recorded output settles behavior where the recorded replies depart from ECMA-262.
- **Recorded replies.** quickjs-ng at `a71d444b` was the live oracle of `tests/js` until jxom removed it. Its replies stay frozen in `tests/js/*.out` and in each graph's `expect`. A new or edited case needs replies written by hand from ECMA-262 or djs, never from the engine.
- **bash 5.3.9 and CPython 3.15** own the goldens of `tests/shell` and `tests/python`. RustPython's list of passing tests sets the floor of regrtest.
- **Release v0.46.1** is the frozen reference of the port. See [Reference engine](#reference-engine).
- **A disagreement is a bug in one engine.** Find which against ECMA-262. Never normalize it away. A deliberate departure goes in `tests/js/departures.txt` with its reason.
- **Bumping a pin is its own change.** It updates `oracle.lock`, reruns the suites of that oracle, and lists every drift in the commit body.

## Layers

```text
workspace.blood    the members and the compiler pin
include/zembed.h   the C ABI, the source of truth for every SDK
src/js/            the engine: values, heap, compiler, dispatch, builtins (pure)
src/cell/          the run protocol and the cell on the engine (pure)
src/files/         the volume, blocks and overlay (pure)
src/shell/         the shell and its utilities (pure)
src/python/        the Python interpreter (pure)
src/intl/          Intl's data and formats (pure), and src/libm/, the engine's math (pure)
src/sdk/           the Runtime: tools, sessions, stores, journal
src/capi/          the exports of include/zembed.h. Only it and pyext have an `@export`
src/pages/         the host's page mapping, commit and release, in C
src/realm/         the realm image and locale files a program links, in C
src/pylib/         the Python image a program links
src/pyext/         the C API bridge of Python, in Blood and C, for builds with C extensions
src/abi/           contract.blood: the shared codes, names and bounds
src/lib/           the JavaScript of the web and Node images
src/draws/         the draws of the simulations
src/scan/          byte scans 32 bytes at a time, for the engine and the SDK (pure)
src/apps/          the programs: zembed_cell, the images' recorders, and the runners of the checks
tools/             scripts that build the images, the cell, the libraries and the Wasm modules
bindings/          the Zig, TypeScript, Rust and Swift SDKs over the C ABI
tests/             corpora with their goldens, checkpoints, recordings, and suites across SDKs
specs/             numbered specs with their models, proofs and planted bugs
bench/             workloads, budgets, and their README
site/              the manual
```

- **`caps: []` keeps a package pure.** The compiler refuses it a file, a clock, entropy or a process, and `repo run tidy` requires it of each package outside `apps`.
- **The host owns every effect.** The cell reads the clock and entropy, and the host settles nested calls. The engine never opens a file, a socket, or a process, so the same code runs natively and in Wasm.
- **Decisions live in a `step`.** `cellrun.step` takes a state and an event and returns a plan, and the cell carries it out. A model test follows the shipped `step` along every edge.
- **Tools.** Write the shell, its utilities and the Python interpreter from scratch. Use other implementations only for comparison. Tools share runtime grants and limits and own their continuations. Never fall back to host executables.
- **The runtime.** "The runtime" always names a `Runtime`, which holds the tools, files, grants and limits. Qualify every other meaning: the C runtime of the Python extensions, the host (Node.js, Bun or a browser) and a setup image. Use "sandboxed" and "sandboxing" only for the limits on what code reaches.
- **Public surface.** Use `Runtime` as the only SDK entry point for execution. Keep `js` and `cell` independent of `sdk`.
- **No dependency.** No other engine or package links into a build. SQLite is the system's.

## Proof packets

Keep runtime chapters in `specs/core/` without an `os-` prefix. Put interpreter chapters in `specs/javascript/`, `specs/shell/` or `specs/python/`. Number each series from `000` for its overview. Link each chapter from the [index](specs/README.md). Keep law IDs independent of chapter numbers.

Keep each packet with its chapter: the chapter in `README.md`, models and planted bugs in `tla/`, proofs and their checks in `lean/`, and simulation cases in `dst/`. In spec chapters, use ASCII for layouts and Mermaid for flows.

1. **`README.md` with numbered laws.** One law per line in the form `- **C1. Statement.** Inv `Name`. Mutation `spec:x`, `code:y`. Test `blood:FILE#NAME`.`, which `repo trace` parses. A test is `blood:FILE#NAME`, `jsdiff:NAME`, `jsmod:NAME`, `sim:NAME` or `schedule:NAME`. jxom approves the laws.
2. **A TLA+ spec** (`<Packet>.tla`) whose invariants are named after the laws, with configs and expected TLC verdicts in `check.tsv`. A `-` verdict must pass. An invariant name must be the one violated. A row at large bounds ends in `deep`, so only `--full` checks it. Witness configs assert a reachable state, so a vacuous spec fails.
3. **Spec mutations.** For each law, a `<packet>-mutation-<name>.cfg` that TLC must reject by that law's invariant.
4. **The code**, with each rule commented by the law it serves.
5. **A Blood model** of the packet, explored to `.Proved` and followed on the shipped code by `conform`. Its state count equals TLC's, which `COUNTS` in `src/apps/repo/tlc.blood` holds.
6. **Code mutations.** For each law, a find and replace in `tla/mutations.json`. `find` must match exactly once. Its `check` names the test that must catch it, or a program from the root. `refused` holds the compiler's error for a bug that the types rule out.
7. **Traceability.** `repo trace` fails when a law lacks an invariant, a mutation, or a test, or when its mutation's `check` does not run that test.

`repo run mutate` runs every table: `specs/*/*/tla/mutations.json`, `specs/javascript/018-cells/dst/mutations.json` and `tests/sim/*.mutations.json`. The control must pass, and a mutant that does not build is a miss. The bridge's table, `specs/python/001-c-api/tla/`, runs in the copy that `tools/pyext/test.sh` makes.

**Proofs.** TLC checks the models within bounds. Where a law rests on a claim about every input, a Lean file proves it with no bound, in core Lean with no library. `specs/javascript/018-cells/lean/Fuel.lean` proves that a sliced run ends as an unsliced run. `repo run proofs` requires each file to check with no output and each planted bug to break the proof. `proofs:fuel` compares the shipped core with the Lean model's executable definitions over every program up to 5 steps, every budget up to 6, and every slice up to 4.

Use these evidence words and no others: proved, model-checked (bounds), compile-time checked, exhaustively tested (domain), conformance-tested, simulated, fuzzed, differential (N). Give the bound or domain every time.

## Simulation

A simulation runs one seed at a time and checks properties, not expected output. Each seed runs a reference, then repeats it under drawn schedules.

| Simulation | Draws | Properties |
| --- | --- | --- |
| `sim:js` (`src/apps/js_sim`) | cells and cases of `tests/js`, fuel slices, snapshots at pauses, forced collections, a shrunk heap, failed allocations | equal runs and fuel, the snapshot's fixed point, a verified heap, refusals at the wrong phase |
| `sim:shell` (`src/shell/jobs_sim_tests.blood`) | scripts, schedules of processes, one failed volume call | the output that bash 5.3.9 prints, and a reported fault |
| `sim:inspect` (`src/shell/inspect_sim_tests.blood`) | scripts | inspection names what execution runs |
| `sim:store` (`src/sdk/store_sim_tests.blood`) | owners of one stored machine | one owner at a time, and no lost commit |
| `sim:durability`, `sim:budget` (`tools/pyprobe/sims.sh`) | every schedule of cuts between durable steps, and budgets across the tools, over the C library | recovery to a committed step, and one shared budget |

- **A failure replays from its seed and commit.** A seed that ever fails joins the gate seeds of `repo run sim`.
- **Planted bugs keep a simulation honest.** Its table names the seeds that must catch each bug. Force a critical schedule instead of hoping for a seed.
- **Draw every setting per seed**: heap size, slice, collection points, failure rate. Add draws rather than fixing one configuration.

## Blood rules

These rules come from Blood's own repository at tag `v0.0.26`: its docs, its agent skill, its standard library and its larger packages. They were read on 29 December 2026. An entry marked **probed** also ran on the pinned compiler. Explain any departure in the commit body.

Citation keys, all under [`anomalyco/blood` at `v0.0.26`](https://github.com/anomalyco/blood/tree/v0.0.26):

- **BA**: `AGENTS.md`. **ST**: `docs/style.md`. **TGT**: `docs/targets.md`.
- **LANG / TRAP / ERR**: `skills/blood/references/language.md`, `traps.md` and `errors.md`.
- **G:name**: `docs/guide/name.md`, which `blood guide name` prints.
- **#N**: an issue in that repository.

### Blood toolchain

- **Pin the fork, on 0.0.30.** Zembed builds with [`wevm/blood`](https://github.com/wevm/blood/tree/dev-wevm), branch `dev-wevm`: release 0.0.30 plus the fixes upstream has not shipped. `tools/toolchain.sh` names the commit and installs it. The fork keeps the version number, so `toolchain: "0.0.30"` in `workspace.blood` accepts the stock release too. Check that `blood --version` prints `wevm/blood` before a measurement.
- **Hold the pin at `3e4dbdcde` until upstream releases 0.0.31.** It is 0.0.30 plus the fork's fixes, on branch `tls-zero`. Later commits of `dev-wevm` remove `std.Gen.take_tape`, which the `verify` package of 0.0.30 calls, so `blood check` fails in each project that depends on Zembed, such as Zeptos. A `.Git` source for `verify` here does not help them. An automatic bump waits too.
- **A bump is its own change.** Blood is a pre-alpha without backward compatibility before 1.0 (BA). A bump runs `blood rewrite --to` for a new release, every corpus, the recorded link order and the benchmarks. Drop the fork once a release holds every fix on it.
- **Install Clang 22 and `wasm-ld`.** Set `BLOOD_CC` and `BLOOD_WASM_LD`. Blood needs Clang 16 or later.
- **`blood test` checks only reached code** (LANG, Tests). Run it for the inner loop and `blood check` for the gate (BA, Workflow).
- **Read signatures with `blood map --sig 'std.*word*'`.** Do not guess a `std` name. Run it in a small package, since it reads the whole workspace.
- **Name the CPU of a benchmark.** Blood defaults to `x86-64-v3` (G:perf). `BLOOD_CPU=generic` builds for every processor, as a release does. Compare speed on `generic` builds: text search was at par on `x86-64-v3` and 2.4 times slower as shipped.

### Blood layout

- **One package per layer.** A package root is flat, without `src/` (ST 2).
- **Folder is the namespace.** A module with its own API is a folder, such as `src/js/regexp/` in `namespace js.regexp`. Split a large module into files of one concept each inside that folder.
- **Open each file with a comment above `namespace`.** It states the module's responsibility, its laws if it has a packet, and what it departs from. A ported file names its `.zig` counterpart of v0.46.1 there once.
- **Use owned structs, `Vec`, enums with payloads and typed indices**, never a simulated address space. The JavaScript heap is one byte buffer because snapshots store that buffer. A script may generate data tables, not function bodies.
- **Tests live in `foo_tests.blood`** beside `foo.blood`. See [Blood tests and verification](#blood-tests-and-verification).
- **A program under `src/apps` that uses the shell or Python names it in its `package.blood`**, which `tools/without/apply.sh` reads.

### Blood naming

- **`UpperCamel` types and variants, `snake_case` functions and fields, `SCREAMING_SNAKE_CASE` constants** (ST 2).
- **The path is the first word.** Write `regexp.compile`, never `regexp.regexp_compile` (ST 1).
- **The verb predicts ownership.** `as_*` borrows, `to_*` copies, `into_*` consumes and `from_*` constructs (ST 4).
- **Write `pub` or `priv` on every item.** Bare items parse as public today and turn private later (BA, ST 2).
- **Fixed argument order.** Put a `mut` output last in `*_into` functions and first in `push_*` and `write_*` functions (ST 6).
- **No `get_` prefix, no `_opt` suffix and no 2-letter file prefixes** (ST 4, ST 2).

### Blood memory

- **The heap is a `Vec<u8>` addressed by `u32` offsets.** Read and write fields through typed accessors over `std.bytes.load_*_le` and `store_*_le_slice`. Its layout is a contract with stored snapshots. Append a pair to `LAYOUT` in `src/js/engine/layout_tests.blood` after a change, and never edit a pair that shipped.
- **No `std.Unsafe` outside the libraries of FFI and `apps`.** Blood's repository allows none (BA, Zero `unsafe`). **Probed:** a property loop ran in 1.74 s on a bounds-checked `Vec<u8>` and in 1.96 to 2.11 s through `MutPtr`.
- **`src/pages`, `src/realm` and `src/pyext` are the libraries that declare `ffi`.** The C of `pages` maps the realm from the program's file, commits heap pages ahead of the top and releases them, and takes whole slices. The C of `realm` holds linked files. `pyext` is in builds with C extensions alone. Add no fourth one.
- **Link a large file with `#embed`, and lend it.** A Blood byte string costs about 170 bytes of compiler memory for each byte: the 36 MB Intl image needed over 6 GB. `realm.Linked.image { stored => ... }` lends the bytes as a `[u8]` that cannot leave the block. The block cannot `fail`, so it assigns a `Result`. Name such a file `*.inc`, since Blood's cache of compiled C watches it like a header.
- **Pure packages reach a system call through a service.** A library cannot `provide` an extern service (`provide it at the root`), so `js` sets `Vm.ask`, `cell` calls `cell.Host`, and the program's layer calls `pages.Sys`. A program that provides it declares `ffi: Ffi {}`.
- **Keep a buffer's unused pages untouched.** `Vec.filled` takes zeroed pages from the system only for a scalar zero, and fills a vector of structs. Hold bits as `Vec<u64>`, or reserve with `with_capacity` and push.
- **Borrow an aligned constant as a view.** `@repr(C) @align(4096)` places a constant struct, and `let v: view T = CONST` keeps its address. `CONST.field` alone passes a copy at another address. Without `@repr(C)` the compiler reorders the fields.
- **Pass state down as `mut vm: Vm`.** There are no mutable globals (G:ffi, Exports). A handle that lives between C calls is a `std.hot.try_box_new_shared` box behind an opaque `u64`.
- **Copy scalars out before a mutation.** A live view blocks writes to its place (G:ownership, rule 4). Offsets are `Copy`, so read the offset, end the view, then write.
- **Borrow first, move second, clone last** (G:ownership, Clone ladder). `v.get(i)`, `Map.get`, `Vec.slice` and `Vec.filter` clone. Use `v[i]`, `get_view`, range slices and `retain`.
- **Never pass a field of a returned view to a call.** `f(vars.at(i).items)` copies the whole field, also with `[..]`. A copy per append took a 50,000-element shell array from 0.25 to 72 s. Pass the place, `vars.map.entries[i].value.items`, or bind the view with `let` first.
- **Keep the value a mutex guards small.** `with_mutex` moves the whole value out and back on each lock. A loop that retakes the runtime's mutex calls `Runtime.let_stop` first, since the mutex does not queue its waiters.
- **Claim a `std.hot` box with a `BoxKey` constant.** `try_box_take` and `try_box_put` each hash the type with BLAKE3, about 150 ns a call. `try_box_lease` with `std.hot.box_key<T>()` in a `const` compares a stored tag.
- **Set a cell's collection threshold through `vm.set_collect_after`.** A direct write to `collect_after` leaves `leave_after` stale.
- **Take `[T]`, `[u8]` or `str` parameters**, not `Vec<T>` (ST 1).
- **Reuse buffers with `clear()`** and reserve with `with_capacity`. Bound every loop, queue and buffer, and turn a reached bound into a typed error.
- **Annotate string slices** as `let tail: view str = s[a..b]`. Without the annotation Blood builds an owned `str` (TRAP).
- **Guest text is bytes.** Keep JavaScript strings, file names and shell words as `[u8]`. A `str` slice traps on a split UTF-8 scalar (TRAP).

### Blood types and arithmetic

- **Refine with one-field structs.** `Value` is a `@repr(transparent)` struct over `u64`, so a number and a heap offset never mix.
- **`+`, `-`, `*` and shifts trap in every build mode** (LANG, Numbers). Write `wrapping_add`, or put `@overflow(wrap)` on a function whose every operation wraps.
- **`x.to_u32()` truncates without a trap** (LANG, Numbers). Assert the range first, or truncate on purpose. A float conversion saturates and turns NaN into 0.
- **Write `@derive(Copy)` on enums and small structs**, up to 64 bytes (ST 1).
- **Match closed enums without `_ =>`** (ST 1), so a new opcode or class fails to compile until each site handles it.
- **Data goes in `const` arrays**, not `Vec` constants (ST 1).

### Blood errors

- **Declare `fails { Error }` with one enum per package** and variants that name the condition: `.NeedGc`, `.Throw` (ST 3).
- **`fails` for errors, `Option` for absence, `Result` only for stored outcomes** (ST 1).
- **Never assert on bytes from outside the process.** An assert traps in every build. A C export returns 0 after a trap, and 0 is `ZEMBED_STATUS_OK`, so each export checks `blood_last_trap_code` (G:ffi).
- **Assert invariants densely**, one condition for each assertion.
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
- **Dispatch with `while true { match op { .. } }`.** Tail calls have no constant-stack guarantee (TRAP). It compiles to one indirect jump. Editing the compiler's output to give each opcode its own jump gained 9% to 12% on a test kernel, so the fix belongs in Blood.
- **Split a hot path from its slow path.** Mark the small one `@inline` and the other `@cold`. Never put both on one function (G:perf).
- **Land each tuning step as its own commit** with its own measurement. Fuel, pauses and snapshots stay equal.
- **Read bytecode through plain checked slices.** `Ptr.read_at` was slower on a small interpreter kernel, and eight-byte loads were within noise.
- **Take one local view of the bytecode.** Repeated `s.byte(i)` on an owned `str` checks where the text lives each time (G:perf).
- **Keep `u64` indexes in loops.** `u32` indexes ran 15% to 33% slower in two of three loops.
- **Write SIMD with `std.simd` and a scalar tail** (G:perf). Put the three-line `Kernel`, `Reference` and `Test` comment above a tuned kernel (ST 1).
- **Keep a `simd<bool, 32>` inside one branch.** Without AVX2, LLVM 22 keeps each lane in a byte of its own once it crosses a branch, as in std's search. Use `src/scan`, whose masks are bytes, and leave byte shuffles out of a path that a baseline build runs.
- **Mark a tuned function `@inline(never)` when its caller is not tuned.** A function built for speed loses that mark once a function built for size inlines it.
- **Fill bytes with `js.fill_bytes`.** `std.slice.fill` compiled to a byte loop in Wasm.
- **Match the opcode byte of Python with literal constants.** `opcodes.blood` holds them, and a test compares them with the tags.
- **Keep an offset's bound in 32 bits.** The compiler then drops the overflow check of the 64-bit sum.
- **Judge a change to an interpreter loop over several workloads.** Register allocation alone moves one by 3% to 5%.
- **Keep the pages of two buffers that copy into each other apart.** Loads stall on a store at nearly the same page offset, so a slab's file pages start 2,048 bytes in.
- **Measure copies on musl.** Its `memcpy` ran 2.6 to 6.7 times slower than Zig's, and it frees blocks of about 8 KB and up slowly (#9187). Reuse large buffers.
- **Build Linux programs for `x86_64-unknown-linux-musl`.** An empty static program started in 0.11 ms with 155 KB resident, against 0.59 ms and 1,564 KB with glibc.
- **Sort through `files.sort_by`, and hash through `files.sha1` and `files.crc32`.** std's stable sort is 5 KB of Wasm for each comparison, and its hashes unroll. `files.SPEED` selects std in native builds and small loops in a Wasm module.
- **Give the shell one pair of layers.** A service compiles its callers again for each pair of layers that `provide` nests. One pair, `Journaled` and `Called`, took `core-sh` from 4,362,808 to 3,103,188 bytes. Run `tools/wasm/build.sh` with `ZEMBED_RAW` and look for a function name that repeats.
- **Run the whole benchmark before a change to a hot path merges.** Tests compare results, not time.

### Blood tests and verification

A module without its row below does not merge.

| Module kind | Needs |
| --- | --- |
| Pure function or codec (numbers, dates, LZ, regular expressions, JSON) | `verify.property` for its laws, `verify.compare` against a slow reference, and recorded vectors |
| Data structure (heap cells, property tables, volume) | a `verify` walk of random operations against a simple model, with the structure's own check after each step |
| Protocol with a TLA+ packet in `specs/` | the packet as a `Model`, explored to `.Proved`, with `conform` on the shipped `step` |
| Collector and snapshots | seeded properties: a collection keeps the reachable graph, and a write then a read returns the same state |
| Interpreter | one test per opcode group, and a run in slices against a run in one piece |

- **Test the contract.** State a law, a boundary or a recorded answer through the module's public functions. Never assert call order or private layout that the format does not fix.
- **Keep `verify` out of the product.** It is a `test_deps` entry, which a release build never links (`blood guide packages`).
- **Model a protocol with `verify.spec<M, S, A>(model)`.** Only `.Proved` counts as model-checked. `.Bounded` and `.Sampled` are evidence, not proofs (`pkg/verify/README.md`). State the bounds.
- **Drive the shipped `step`, not a copy.** `conform` replays each edge of the model on the real code.
- **Plant a bug in each check.** `verify.breaks(..).assert_caught()` requires the check to fail on a wrong implementation.
- **Pin a found failure.** Pass its `bt1_` token through `regress:`, so the shrunk case runs on every later test.
- **Fuzz each parser of outside bytes.** Take `(seed: u64, mut t: std.Tape)` and run `blood test --fuzz`. It runs on Blood's VM, so a test that reads the host has `@tag("host")` and takes `--release --seeds 0:1000`. Snapshots, images, JSON, source text and block files are outside bytes. A committed corpus in `tests/` runs once in `repo run test:corpora`.
- **Run the memory and arithmetic checks.** Run each module's tests with `blood test --release --guard` and `--asan` before it lands.
- **State contracts with `requires` and `ensures`** on functions whose misuse corrupts the heap, such as cell allocation and span arithmetic. They are runtime checks (LANG, Types), so keep them off the interpreter's fast path and use `assert` there.
- **Budget the hot paths.** `@budget(max_heap_allocs: 0)` on a private test wrapper fails a build that starts to allocate, since a budget stops inlining (G:perf).
- **Blood has no whole-program proof.** The Lean proofs in `specs/` cover their models, and a test, a property or a fuzz run covers only what it ran. Say which one backs a claim.

## Tools

Shell scripts in `tools/` hold no logic beyond the build. Write a tool in Blood under `src/apps`. Python stays for tables and probes, and Zig for linker steps that read LLVM IR.

- **`tools/host.sh` builds what a host links**, once per hash of the sources, into `blood-out/KEY`. Almost any edit under `src/` rebuilds all of it, and only the newest KEY stays.
- **`tools/images.sh` records the images with Blood alone**, through `src/apps/jsimage` and `src/apps/pyimage`. `empty` writes stand-ins that let a fresh checkout compile.
- **`tools/release.sh TARGET OUT` builds the C library of each target**: the six Rust targets, the four Swift ones, both musl ones and wasm32. `tools/link/clang` stands in for the compiler of the final link and archives the objects, since `--emit staticlib` covers Linux alone here (TGT, #354, #4565). Zig supplies the C headers of Apple and Windows.
- **`tools/cell.sh TARGET OUT` builds the cell a release ships** for both Linux and both macOS targets. The macOS link runs `ld64.lld` against Zig's list of libSystem's symbols. The cell names macOS 15.0, since Blood waits with `os_sync_wait_on_address` of 14.4. `src/capi/wait.c` supplies that call, so the libraries keep older minimum versions.
- **Link `zembed-cell` in the order of its calls.** `tools/order/functions.txt` puts the functions of a start first. The kernel maps text in 64 KB windows, so one cell held 1,760 KB of the text without the order and 676 KB with it. The mark `*` keeps a function compiled for speed, and the rest compiles for size. Record the list with `tools/order/order.zig` after a compiler bump or a change to a hot path. Keep the old marks. `tools/order/natives.js` covers natives that the bench never calls.
- **Link the C library in the order of `tools/order/library.txt`.** A process maps text in 64 KB windows, and a first Python run held 5,004 KB of it before the order and 2,224 KB with it. ELF libraries alone take the order. A Mac names the linker in `ZEMBED_LD`.
- **The library's cold code compiles for size.** Every target but Wasm takes the marks `*` of `library.txt`, through `tools/order/size`. A marked function keeps its speed, and so does what Clang inlines into it. A function earns the mark by its share of a script, and a large one needs more. Record order and marks with `tools/order/order.zig` after a compiler bump or a change to a hot path. Record `functions.txt` first, since the library takes its marks too. The file's header holds the commands. The samples cover the benchmarks, `natives.js`, file calls, sessions, checkpoints and stores.
- **Wasm engines compile a function whole on its first run.** `tools/wasm/build.sh` keeps the natives of each module apart, and `pack.sh` caps the inlining of a function with one caller at 2,000 bytes.
- **A library's symbols are short, and keep the function's name.** Blood's symbols hold hashes, which took 2 to 6 MB of each library. `tools/link/names.awk` turns `blood$js_js.run.fast$0a04...` into `zembed.js.run.fast`. An ELF library also leaves out what no call of `zembed.h` reaches.
- **Zig's linker for macOS misreads two kinds of name.** It adds a second `__TEXT` segment for `segment$start$__TEXT`, and it takes a thread-local variable's initial value for an address when the name lacks the end `$tlv$init`. Either program links, and no Mac runs it. `tools/release.sh` and `tools/link/names.awk` avoid both, and `repo run link` checks them on any host. Run it after a compiler bump.
- **`--trap brief` drops the source location that a trap prints** and keeps the check. To find the location, run the same input on a build without the flag.
- **`tools/wasm/build.sh KIND OUT` builds a Wasm module.** KIND is `cell`, `cell-ts`, `core`, `core-sh` or `core-py`. It turns off the paths of `src/js/features.blood` that the module leaves out, and compiles with `--opt z --trap brief --lto full`. `--opt z` honors `@inline(always)`, which would cost the cell 350 KB, so the script builds a copy of the tree with `@inline` in its place.
- **`tools/wasm/link.zig` is the linker of the modules.** It edits the LLVM IR of the whole program and optimizes it a second time. Its header states each edit and why. Add a function to `hot` when a Wasm profile names it or a small accessor it calls. `loop` compiles for speed and holds the dispatch loops alone. `pool.zig` runs last and keeps repeated constants in globals.
- **Compare two Wasm modules through `tools/wasm/lockstep.mjs EXPECTED ACTUAL`.** It checks replies, waiting lists, snapshots, and thaws across the two.
- **Do not use LLVM 22's `experimental-mv` ABI.** It reads the second result of a call before the call when the first result is used to its right.
- **A wasm32 library takes its memory from the program that links it.** Blood's allocator and Rust's both claim the memory above `__heap_base`. `link.zig` sends Blood's calls to `src/capi/heap.inc.h`, which calls the program's `zembed_block_alloc`.
- **Leave an interpreter out with `ZEMBED_INTERPRETERS=none` or `sh`.** `tools/without/apply.sh` puts a stand-in in place of the package `shell` or `python` in a copy of the tree. A new name that `sdk` calls in either package goes into its stand-in too.
- **Link C extensions with `ZEMBED_PY_EXT=DIR`**, into a Linux library or the module `core-py`. `tools/pyext/apply.sh` prepares the copy of the tree and names the extensions in `python/features.blood`. The tree itself names none, so each hook in `python` folds to nothing. Guard each use of `Vm.ext` with `EXTENSIONS`.
- **Test C extensions with `tools/pyext/test.sh`.** The packages `pyext` and `src/apps/py_ext` link C, so only its copy has them in a workspace. Without `-k` it also follows the protocol model on the real bridge. A new step of the model needs a function in `src/pyext/model/_capi_model`.
- **C and Blood never hold the machine at once.** `pyext.serve` puts the machine in a `std.hot` box while C runs, and each `px_` export takes it for one step and calls no C. So C calls back at any depth, and `longjmp` crosses no Blood frame.
- **`python3 tools/tables.py --check` compares the generated tables with their sources.** Run it without `--check` after a source changes. A new native adds its line to `tools/pylib/natives.txt`.
- **Add a shared code, name or bound to `src/abi/contract.blood`, then run `repo abi`.** Never write one by hand in an SDK. `repo run tidy` fails on a stale table.
- **Name prebuilt programs by variable.** `ZEMBED_PROGRAMS` names a folder with `conform`, `corpus` and `js_sim` for `repo run`, `ZEMBED_CORE_WASM` the 18 modules for `bindings/ts/scripts/wasm.ts`, `ZEMBED_ZIG_HOSTS` prebuilt Zig hosts, and `ZEMBED_LIB_DIR` the crate's libraries.
- **Measure coverage with `repo run coverage`.** It holds 91% of the lines of `src/sdk` and 79% of `src` under kcov 43. Raise a floor when tests reach more code.

Release flags that a new target needs:

- **Set `BLOOD_CPU=generic`.** The default is `x86-64-v3` or `armv8.2-a`, which an older processor stops on.
- **Set `--rt-prefix zembed`.** Two Blood static libraries in one program otherwise share symbols (G:ffi).
- **Build Apple objects with `--lto off`.** `--release` leaves LLVM 22 bitcode in them, which Apple's linker does not read. Compile their C with Zig's Darwin headers, which `ZEMBED_HEADERS` names.
- **Remove `.drectve` from COFF objects.** It exports each `@export` by its old name and asks for the shared C library, which a program with a static one must not link.
- **Call one Blood function of a package whose C a Wasm module needs.** Blood leaves the C out when the program uses only the package's service, so `src/capi` calls `pages.serves()`.
- **Call `__wasm_call_ctors()` once** before any other export of a Wasm module (G:ffi).

### Reference engine

Release v0.46.1 holds the Zig engine that this core ported, bug for bug. It never changes.

- **`tools/reference.sh [recorders]` builds it** in `~/.cache/zembed-reference` with the overlay of `tools/reference/`, and prints the folder of its programs. A second run builds nothing.
- **`tests/replay` holds recordings of it.** Each records operations with their state, report, fuel, heap top, collections and snapshot hash, and `repo run test:js:replay` runs the same operations here. The change that first alters fuel, the spec version or the heap's layout on purpose replaces the files it reaches.
- **`repo run vs:reference` records more seeds than the repository holds** and replays them. Run it before a change to the interpreter's fuel, allocation order or collector. `tools/pyprobe` holds the same for Python: `conform.py` for the 820 cases and `fuzz.py` for drawn programs.
- **A difference is a decision.** State it in the commit body with the oracle that shows the reference wrong.

## Host APIs

- **One release.** Release publishes all three SDKs from the commits since the last tag, on each push to `main` that passes Verify and on dispatch (see [CI](#ci)). Write imperative subjects for the generated release notes. Mark a breaking change with `!` before the colon, as in `feat(cell)!: remove an option`. This bumps the minor version and resets the patch. Other releases bump the patch. Only the tag carries the version commit.
- **One table.** Shared codes, names and bounds come from `src/abi/contract.blood` through `repo abi`.
- **One contract.** Mirror the Zig, TypeScript, Rust and Swift APIs in the same change. Match defaults, limits, status codes, events, errors and snapshot behavior. Use each language's casing. Document language constraints in both affected modules and the commit body.
- **File calls.** A view whose host gave no callback keeps its box for the whole call (`View.alone`), and `zb_release` waits for it. No host code but a read's `allocate` may run then. A new host callback must clear `alone`. `tests/sdk/threads.c` checks it, in the group `stack`.
- **The last file's short way.** `Volume.again` serves a host call on the file of the last call. A new condition that changes what `Core.file` or `Volume.apply` answers goes into `Core.direct` or `Volume.again` too, with a case in `again_tests.blood` or `src/sdk/files_tests.blood`.
- **Tool names.** Use established Unix command names (`sh`, `grep`) and Node or Bun API names (`fs`, `readFile`, `readdir`). Match the name to the behavior. Reserve implementation names such as `bash` and `node` for compatible implementations.
- **Registration.** Register tools through `tools` and define custom actions with `tool()`. Guests call `tools.name.action()`.
- **Swift.** `bindings/swift` drives the runtime core through its C ABI. `tools/host.sh swift` builds `Zembed.xcframework` with the image `ZEMBED_IMAGE` names, since a Swift package cannot pass features to a binary target. Each release uploads the default image's xcframework, and the tagged root `Package.swift` names its URL and checksum.
- **Zig.** `bindings/zig` is the Zig SDK over the C ABI, and its [rules](bindings/zig/AGENTS.md) are its own. The root `build.zig` is the package that `zig fetch` takes. No other Zig is a part of the product.
- **One engine.** Keep execution, fuel, snapshot validation and call state in the core. Never dispatch an outstanding call again on restore.
- **The C ABI is the source of truth.** Every rule an SDK applies lives behind `include/zembed.h`. This covers validation, defaults, derived values, refusals, error mapping and cached state.
- **Bindings are thin.** A binding builds and parses the wire JSON and maps statuses to its error type. It also bridges host callbacks and offers language types such as `Decodable` or serde inputs.
- **No logic in one SDK.** If a binding needs a check or a value the core lacks, add it to the core and the contract first. Then call it from every SDK in the same change.
- **Parity means parity with the core.** Compare each SDK with the C ABI, not with another SDK. A gap in one SDK is a missing call, never a copy of another SDK's logic. Close it in the same change: the contract's `missing` list records old gaps and never covers new work, and a Swift change runs `swift test` on a Mac satellite.
- **Reply order.** When a host checkpoints queued results, save their delivery order and cursor with the cell. Sorting by call ID can change the winner of `Promise.race` and the next tool call, even when every call receives the right value.
- **Wide waits.** Keep a drain in issue order without a scan, shift or full report per answer. Check growth from 1,000 to 10,000 calls in FIFO, reverse and shuffled order through every SDK. Measure bridge bytes in the Zig binding's `test-abi` as well as elapsed time in `test:sdk:conformance`.
- **Shared conformance.** Ship each new or changed runtime primitive with shared success and failure cases in the same change. Extend [the SDK suite](tests/sdk/parity.ts) across TypeScript, Zig, Rust and Swift. The Swift worker runs only where `ZEMBED_SWIFT_PARITY` names it, as the Swift CI job does. Exercise each affected public path. Manual settlement does not test automatic dispatch.
- **One comparison.** Use identical sources, limits and host replies. Compare each stop, output, pending call, stored value and host effect. At a limit, check both sides of the boundary and which effects never ran. Explain each normalization. Test snapshot transfer across hosts, not just round trips on one host.
- **Examples.** Pair each shared feature with runnable examples in `bindings/zig/examples/`, `bindings/ts/examples/`, `bindings/rust/examples/` and `bindings/swift/Examples/`. Show the call through `Runtime` in the feature's guide under `site/src/content`, not in the README. Copy whole lines from the examples.
- **Uphill.** Apply the language rules in `.agents/uphill/rules.md` to their own bindings. Run `npx --yes uphill@0.0.15` from the root with Bun, Cargo, Clippy and rustfmt available. The TypeScript pack reads the Git index. The Rust pack requires a root Cargo workspace with `bindings/rust` as a member.

```sh
# Check shared execution cases and all nine snapshot paths from the repository root.
repo run test:sdk:conformance
```

## Testing

- **Test every observable behavior change.** Add or extend a test that fails on the old behavior and passes on the new. Prefer an end-to-end test through a real host, then a Blood test through a module's public functions.
- **Design each test to fail on a plausible wrong implementation.** Name the likely mistake first, then pick an input where the right and wrong answers differ: both sides of a bound, a slice that ends inside a match, a collection between two allocations of one operation, a snapshot taken in a generator.
- **Derive expected values from outside the code under test.** Use recorded replies, djs's output (`//=` lines), test262, bash, CPython, a TLA+ or Lean model, or a hand computation written in the test. Never run the engine to produce the expectation it is then checked against.
- **Plant the bug before trusting the check.** Put it in a table that `repo run mutate` reads. For other checks, apply the bug by hand, watch the check fail, revert, and record the bug in the commit body.
- **A bug fix lands with one regression test that fails without the fix.** Prefer a case in a corpus or a seed over a new kind of test.
- **Record the evidence.** For changes other than bug fixes, an existing test suffices if the commit names it and records the failure it caught. If behavior stays the same, explain why in the commit instead of adding a test.
- **Put each behavior in the corpus that reaches it.** A behavior of a cell is a case in `tests/js` with its replies in the `.out` file beside it. A module graph is a case in `tests/js/modules.txt`. A shell or Python behavior is a case in `tests/shell` or `tests/python` with the golden of bash or CPython. A race between fuel, snapshots, and collections is a property of `sim:js`.
- **Write no unit tests in the bindings.** Their tests import only the public module and sit beside it: `src/<module>.test.rs`, `src/<Module>.test.ts` and `bindings/zig/tests/`. Rust's layout departs from the Rust pack's `tests/` rule to match TypeScript's.
- **No fakes of our own code.** Tests drive the real engine, the real cell, and real child processes, against recorded output.
- **Waits are bounded.** jsdiff fails a case still waiting after 64 rounds, and test262 fails a test after 200 million units of fuel or 20 s.

## Size and speed

- `bench/budgets.txt` holds the byte budgets of the shipped cells and core modules. `repo run budget` checks them.
- **Measure speed with `bench`.** `bench/programs.sh DIR cells|wasm|shells|python` builds the programs, `bench compare --zembed NEW --baseline OLD --rounds 15` fails when a row takes over 20% more, and `bench sizes NAME=PATH...` checks files against the budgets. Uphill scores the metrics, and `bench/README.md` holds the latest tables.
- After `uphill --compare HEAD`, run `jq -e -f bench/regressions.jq .uphill/report.json`. A slowdown in one workload can pass `--require-targets` when the p90 stays below its target.
- Raise a budget only for a change that has to grow, with the bench table and the cause (a per-function profile for Wasm) in the commit body.
- Benchmarks measure stripped release builds, as shipped. Run baseline and candidate on the same machine, in alternating runs, with nothing else running. Orb timings vary by 20% or more.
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

- No semicolons and no em dashes in prose. `repo run tidy` checks `AGENTS.md`, `README.md`, `CHANGELOG.md`, `bench/README.md`, and `specs/`. Inline code and code blocks are exempt.
- Use plain technical words.
- Write about the code, not the reader. No second person.
- Describe behavior in technical terms, not by the experience it produces. Prefer precise verbs (returns, sends, rejects, emits, throws) over conversational ones (hands, gets, gives, tells, knows).
- State invariants and reasons the code cannot show. Leave out justification the code already makes plain.
- Write numbers with their units and their source: "768,216 bytes, `repo run budget`".
- Do not document planned behavior as if it exists. Say "lands in M<n>".

### Sentences

Apply its writing rules, not its dictionary.

- Use the short, common word: "use", "start", "before", "about", not "utilize", "commence", "prior to", "approximately". Technical names are always valid.
- Use one word for one thing, and give each word one meaning. Do not switch synonyms for variety. The terms here are runtime, engine, realm, cell, host, run, slice, fuel, snapshot, packet, law, and oracle.
- Keep an instruction to 20 words or fewer and a description to 25. Give one instruction per sentence.
- Put a condition before the instruction it controls: "If Java is missing, install it first."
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
- **README.** It holds only Overview, Quick Prompt, Usage (one example per SDK), Installation and Tools. Each tool gets one example and a `Guides:` line of links. Every other feature, guide, recipe, recovery flow, manual-cell loop or second example goes in the manual under `site/src/content`, and the README at most links it. Moving a section out of the README is the fix, never adding a heading. `repo run tidy` rejects any other section or a second example per tool.
- **Tools.** Show each tool inline in the README with one example. Mark future tools as planned in the table and in each placeholder snippet.
- **Usage examples.** Each TypeScript example must stand alone. Include imports, `await using runtime = await Runtime.create({ ... })` with inline options and the tool call. Copy each `zig` block verbatim from a program in `bindings/zig/examples/`.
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
- **The scope is optional and names the area:** `engine`, `cell`, `shell`, `python`, `sdk`, `spec`, `bench`, `tools`, or `agents`. Leave it out when a change spans several.
- **The summary is an imperative in lowercase,** with no trailing period.
- **The body says what changed and the evidence,** in a few wrapped lines, and stands alone for a reader who has not seen the thread.
- **State the change, not the reason,** in the codebase's identifiers.
- **A `fix:` commit adds or edits a test source:** a case in `tests/js`, a sim seed or property, or a planted bug.
- **Push small commits to `main`,** one logical change each. Verify runs the fast gates on each push, and Nightly runs the rest.
- **Address every open automated review comment before merging, for up to five rounds.** Codex comments on a pull request's lines. A lower Uphill score or a Socket alert counts as a comment too. Fix each problem, or reply with the reason it stays. A round is one push and the reviews it brings. After the fifth round, merge and list what remains open in a comment.
- **Merge without waiting for a review that has not arrived.** Whoever merged the pull request still handles its late comments, in a follow-up pull request. A follow-up continues the same count of rounds.
- **Never commit generated output:** `blood-out/`, `zig-out/`, `.zig-cache/`, or the recorded images.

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

- **The realm occupies part of the guest heap.** Check the smallest `Runtime` heap with `cargo test --features node --test runtime machine`. The Node image alone exceeds 1 MiB, which suffices for the default image.
- **A closure can outlive its source slot.** Reusing `sources[2]` across turns leaves `Function.prototype.toString` with offsets into unrelated text. Keep the source on the heap with the script's code.
- **`jsdiff` hashes comments too.** After a comment edit, recompute the first 16 SHA-256 digits over the source that the runner joins. Keep the recorded replies intact.
- **A jsdiff case that redeclares a binding of its file's header runs nowhere.** Every engine reports the same SyntaxError, which jsdiff counts as a match, so `primitive-conversion-natives` passed with its fix removed until its `p` became `pv`. Check that a new case ends with status 1.
- **Recorded replies came through glibc's libm.** Its `cbrt`, `atan`, `asin`, and `acos` are not correctly rounded, so jsdiff allows 1 ulp in a case whose every `Math.` call is one of them. The engine's fdlibm computes the same on every platform.
- **An array in the test262 host inherits the test's setters.** Two Promise cases install a throwing setter on `Array.prototype[0]`. The host keeps output in a string so `$DONE` can report success without a call to that setter.
- **A loaded machine times out slow test262 files.** Run them alone with `conform --test ROOT NAME --all` before reading a timeout as a failure.
- **A new case in `tests/js` shifts the seeds of `sim:js`.** Run the simulation's planted bugs after a corpus edit. Force a critical schedule in the simulation, such as a collection during a match.
- **Embedded JavaScript comments can change the realm image.** Function offsets enter the heap, and snapshots check the base image's hash. To check compatibility, thaw a snapshot from the previous binary in the new one.
- **A collection keeps what its count no longer covers.** Shrinking an array left the removed values in its elements cell, and a Map delete left a hole that no insert reused, so both pinned memory until the collector cleared array tails and compacted sparse collections.
- **A lookahead that fails keeps its diagnostic unless it calls `Parser.forget`.** The first diagnostic wins, so a skip that misread `/\d/` as an escape reported its error in place of the real one.
- **An array written over its own operands needs a copy first.** The LZMA decoder diverged at the first rep match when `reps[0]` changed before `reps[1]` took it.
- **`test_pivot_number_of_levels_larger_than_int32_warns[False]` depends on when the guest collects.** It fills the 32 MiB C heap, so a change to guest allocation can flip it.
- **A fleet can outgrow a buffer for `/proc/self/maps`.** Each cell adds mappings. Cache the executable's image offset and parse only complete lines. Measure PSS, since RSS counts each mapping of the same pages.
- **Linux starts a child's peak memory at its parent's peak.** Start measured programs through `bench usage`.
- **kcov reads LLVM line tables and does not follow `exec`.** Each test262 worker runs under its own kcov, and `tools/coverage.sh merge` joins the reports. `coverage:sdk` leaves its image selected, so run `tools/images.sh realm esnext` afterwards.
- **TLC writes a `_TTrace_` spec beside the module for every violation.** Rows of one spec that run at once share its directory and a file name made of the second, so `repo tlc` passes `-noGenerateSpecTE`.
- **Lean prints deprecation warnings, and the proofs fail on any output.** Pin Lean in `tools/ci/install.sh` and fix warnings in the same change as a bump.
- **A wait for a build slot counts against a mutant's time limit.** On a machine that limits builds, hold one slot for a whole run of `repo mutate`.
- **`tools/pyprobe/sims.sh` exits 3 when its library does not build**, which is no caught bug.
- **CPython's directory times are the host's own.** The messages of `test_tarfile` and the fuel of about ten modules move between two runs of one engine.
- **Swift on Linux needs its linker named.** Run `tools/host.sh swift`, then `swift test -Xswiftc -use-ld=lld -Xlinker -L/usr/lib/x86_64-linux-gnu`.
- **A day of builds fills an orb's 64 GB disk.** Check `df -h /` when a build fails with an odd error. Clear old entries of Blood's and Zig's caches, and `blood-out`.
