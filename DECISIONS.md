# Decisions

Each entry records what a change established, the commands that proved it, the numbers, and the answers to the review questions in `AGENTS.md`. Newest first.

## 2026-12-12: zembed holds the engine, its cell, and every check that covers them

The engine moved from zeptos's `src/js` at `c4c08d96` to `src/`, with its root renamed from `js.zig` to `zembed.zig`. The cell moved with it, since every check drives the engine through a cell: `src/core/cellrun.zig` became `src/cell/cellrun.zig`, `src/cell/js_cell.zig` became `src/cell/cell.zig`, and the quickjs-ng cell became `src/cell/qjs.zig` and `qjs.c`. The engine imports nothing outside `src` except the optional `zjs_modules` flag of its root. `LICENSE-djs`, the fdlibm and ARM optimized-routines notices, and the djs `21eda41a` citations came along unchanged.

### The checks came along, and each still catches its planted bugs

| Check | Command | Result on this tree, 4-core orb |
| --- | --- | --- |
| Differential corpus | `zig build jsdiff` | 977 cases, 0 failed, `surface` a listed departure, 39 s with the build |
| Module graphs | `zig build jsmod` | 44 cases, 0 differ |
| Simulation | `zig build sim` | 400 seeds, 0 failures, 45,536 pauses, 4,100 thaws, 2,277 collections, 79 s with the build |
| TLA+ | `zig build spec lab -Dtla2tools=...` | 36 rows as expected, 193 and 515 states walked in the module labs |
| Planted bugs, packets | `zig build mutate -Dpackets=cellrun,jobs,modules` | 17 of 17 caught, J1 by its jsdiff case under `mutants` |
| Planted bugs, sim | `zig build mutate -Dpackets=sim-zjs` | 11 of 11 caught |
| Lean | `zig build proofs -Dlean=...` | the proof checks with no output, 3 of 3 proof bugs and 2 of 2 fuel bugs caught |
| Fuel lab | part of `proofs` | 47,775 cases, 0 mismatches between the Zig core and the Lean model |
| test262 | `zig build test262` | 38,253 of 39,365 pass, the count zeptos recorded, 7 min 20 s on 4 workers |
| Sizes | `zig build budget` | `zembed-cell` 2,114,280 bytes, `zembed-cell.wasm` 768,216 bytes |

The examples ran: `examples/evaluate.zig` printed `91`, and `examples/cell.zig` printed the report of a thawed cell that awaited `tools.lookup` and finished with `answer: 42`.

### What changed from zeptos, and why

- **`jsdiff` has a departures list.** `surface` differed on zeptos's main too, so `zig build jsdiff` never passed there and stayed out of CI. `tests/js/departures.txt` names it with its reason, as V8's status files list expected outcomes, and a listed case that starts to match fails the run. `jsdiff` now runs in `verify`.
- **The oracle cells build ReleaseSafe.** A Debug quickjs-ng took 4 minutes over the corpus. `jsdiff`, `jsfuzz`, and `cell-metrics` share one ReleaseSafe build of each cell process.
- **The sim builds ReleaseSafe.** A Debug sim ran 400 seeds in 4 minutes, a ReleaseSafe one in 79 s with its build. Its check script builds the image tool Debug and the sim ReleaseSafe, so a clean run of 200 seeds took 85 s against 205 s, and the six tables share one clean run.
- **test262 fails on a changed error.** quickjs-ng's `run-test262` reports a failure whose message changed, and zeptos's runner compared paths only. A listed `timed out` depends on the machine, so it matches any failure. The runner also takes `--shard I/N`, and CI runs eight shards.
- **The fuel lab compares the Zig core with the Lean model.** `Fuel.lean` gained an executable `main`, and `tests/labs/fuel_lab.zig` drives `cellrun.step` over every program of up to 5 steps, every budget up to 6, and every slice up to 4. Two planted bugs in `cellrun.zig` that no assertion trips, failing one unit early and charging a unit per proceed, each fail it (`spec/cellrun/fuel.mutations.json`).
- **Lean 4.36.0 deprecated `if_pos` and `if_neg`.** The proof uses `ite_eq_left` and `ite_eq_right`, since the step fails on any output.
- **CI seeds from the commit.** The sim runs its 400 gate seeds and 200 seeds from the commit hash, and jsfuzz starts at the same seed, as TigerBeetle's CI seeds its VOPR.
- **The unit tests left.** `src/cell/qjs.zig` held 14 tests and `tools/tlc.zig`, `tools/graph.zig`, and `tools/tidy.zig` held 7. jsdiff covers the first, and the planted bugs exercise the tools.

### Research adopted and left out

The verification practice of TigerBeetle, FoundationDB, AWS, seL4, CompCert, V8, SpiderMonkey, and quickjs-ng was read for what fits a 30,000-line single-threaded interpreter with integration tests only and zero dependencies.

- **Adopted:** commit-hash seeds for the sim and jsfuzz (TigerBeetle `src/stdx/testing/fuzz.zig`), a Lean model as an executable oracle (AWS Cedar, arXiv 2407.01688), changed-error failures in test262 (quickjs-ng `run-test262.c`), an expectation file for known departures (V8 status files), and a date-seeded nightly sim at 50 times the gate.
- **Kept from zeptos, and each matches a leading practice:** seeded deterministic simulation with fault injection, snapshot and thaw, and forced verified collections (TigerBeetle VOPR, FoundationDB), TLA+ models with labs that walk the real code along each state-graph edge (AWS's model-based conformance), planted bugs that every check must catch (FoundationDB's rule that a test must be able to fail), and differential fuzzing with reduction (Fuzzilli's differential mode, Csmith).
- **Next, ranked:** an OOM sweep that fails the k-th allocation for every k of each corpus case, as SpiderMonkey's `oomTest` does. GC zeal that collects every N-th allocation, as `gczeal(2,N)` and V8's `--gc-interval` do. Swarm switches in jsgen, which found 42% more distinct compiler crashes in Csmith (ISSTA 2012). EMI dead-code variants in jsgen. A peephole on and off differential. Reachability marks for rare events, as FoundationDB's `TEST()` and TigerBeetle's `marks.zig` do. Each needs its own planted bug first, and an end-of-run heap check tried here had none that only it caught, so it stayed out.
- **Left out:** Fuzzilli itself, which needs Swift and targets JIT bugs this engine cannot have. OSS-Fuzz, which needs libFuzzer C targets and outside infrastructure. seL4-scale refinement proofs, which took about 31 person-years for 8,700 lines of C. Extraction from Lean and SMT checking, since Zig is no extraction target and a solver is a dependency. ASan and TSan, which do not apply to Zig code in one thread. The P language, which duplicates TLA+. A mutation-score gate, since hand-planted bugs per law are the gate.

### Packaging follows the leading Zig libraries

The patterns come from ghostty `90c60853`, TigerBeetle `700761be`, zig-clap `dd42665b`, ZLS `d063b84f`, libxev `451a2bc0`, zigimg `7bc6e14b`, and Zig 0.17.1's `zig init`.

- **`build.zig.zon`** names `.zembed`, a fingerprint, `0.1.0-dev`, and explicit `.paths`, so a consumer downloads the engine and the cell without the checks, the vendored oracle, or test262 lists.
- **`build.zig`** checks the Zig version at comptime, as ghostty does, since 0.17.1 does not enforce `minimum_zig_version`. It exposes the `zembed` and `cell` modules and the `zembed-cell` artifact, then returns when it is not the root build (`b.isRoot()`), as ZLS does.
- **CI** installs pinned tools with sha256 checks (`tools/ci/install.sh`) instead of `mlugg/setup-zig`, which keeps CI free of third-party setup code and adds TLC and Lean.
- **Releases** check the tag against `build.zig.zon`, as ghostty does, and attach `zembed-cell` for four targets, the wasm module, and `SHA256SUMS`, with the `zig fetch` line in the notes.
- **Docs** come from `getEmittedDocs()` and publish to `gh-pages` at `docs/`, beside Uphill's reports.

### Review questions

- **Best practice.** The layout follows ZLS's root-only configuration and ghostty's version check. The checks follow TigerBeetle's commit seeds and AWS's Lean oracle.
- **Best approach.** A vendored copy in zembed of the zeptos cell lost to moving the cell: every check drives the engine through it, and two copies would drift.
- **Scales.** CI splits by packet, by sim table shard, and by test262 shard, each job under 5 minutes on 2 vCPUs. The fuel lab's domain grows as 4 to the power of its program length.
