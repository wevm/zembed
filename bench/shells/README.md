# Shell benchmark

These workloads compare Zembed's shell with just-bash, psh, bash 5.3 and dash. Each sample runs one script in a fresh process. A result counts only when its stdout and status match bash 5.3. [`plot.py`](plot.py) writes every median to `bench/shells.md` and the charts to `bench/charts`.

```sh
# Record bash 5.3's results, compile the TypeScript SDK, then compare every shell ten times.
BIN=/tmp/zembed-programs
bench/programs.sh "$BIN" shells
"$BIN/bench" shells --record /path/to/bash-5.3
pnpm --dir bindings/ts exec tsc --noEmit false --declaration false --outDir /tmp/zembed-ts
cp bindings/ts/src/internal/*.wasm /tmp/zembed-ts/src/internal/
export ZEMBED_BENCH_PSH=../psh ZEMBED_BENCH_TS=/tmp/zembed-ts
taskset -c 2,3 "$BIN/bench" shells --zembed "$BIN/bench-shell-host" --bash /path/to/bash-5.3 \
  --dash /usr/bin/dash --psh ../psh/target/release/psh --node "$(which node)" \
  --bun "$(which bun)" --psh-checkout ../psh --rounds 10 --samples bench/shells.csv
# Trace memory and CPU over time, then rebuild the charts and tables.
uv run --with matplotlib==3.11.2 python bench/shells/trace.py /tmp/zembed-shells \
  zembed=native="$BIN/bench-shell-host" bash=native=/path/to/bash-5.3 \
  psh=native=../psh/target/release/psh zembed=node=node just-bash=node=node psh=node=node
uv run --with matplotlib==3.11.2 python bench/shells/plot.py > bench/shells.md
```

## Shells

| Shell | Revision | Build | How a script runs |
| --- | --- | --- | --- |
| Zembed, native | this checkout | Zig 0.17.1 ReleaseSafe, stripped, `smp_allocator` | [`host.zig`](https://github.com/wevm/zembed/blob/v0.46.1/bench/shells/host.zig): `Runtime.create` with `sh()`, then `runtime.sh.exec` |
| Zembed, Wasm | this checkout | `zembed-core-sh.wasm`, `wasm-opt -Oz`, the SDK compiled by `tsc` as the package ships | [`host.mjs`](host.mjs): the TypeScript SDK's `Runtime.create` and `sh.exec` |
| just-bash | [3.6.5](https://github.com/vercel-labs/just-bash/tree/d24d395cb311cf79f074dbe87a8bacffc9b804f9) (`d24d395c`) | npm package, [`pnpm-lock.yaml`](pnpm-lock.yaml) | `new Bash({ files, cwd })` and `bash.exec` |
| psh, native | [`234d9a99`](https://github.com/earendil-works/psh/tree/234d9a999dd82bed91046b018feedb2a2016a123) | Rust 1.100.1, `cargo build --release -p psh` | `psh SCRIPT` on a copy of the files |
| psh, Wasm | `234d9a99` | `scripts/build-wasm`, profile `wasm` | `js/psh.mjs`: `loadPsh`, its in-memory host, `psh.run` |
| bash | 5.3 patch 9 | GCC 14.2.0, `./configure && make` | `bash SCRIPT` on a copy of the files |
| dash | Debian 13's 0.5.12 | Debian package | `dash SCRIPT` on a copy of the files |

The psh pin matches the conformance corpus in [`tests/shell`](../../tests/shell/README.md). Native bash, dash and psh run GNU coreutils, grep 3.11, sed 4.9, gawk 5.2.1, jq 1.7, ripgrep 14.1.0 and git 2.55.0 from Debian 13. Native psh runs its own utilities and starts git as a process.

The sandboxed shells run at their defaults, except that just-bash's command, loop, iteration and work counts rise to 2^31 − 1 and its call depth to 10,000, so no workload reaches them. Zembed runs at the SDK's ceilings, 10 billion fuel and a 64 MiB heap, on both the TypeScript and Zig hosts.

## Provenance

| Cases | Source | Path at the pin | License |
| --- | --- | --- | --- |
| `psh-*` | psh `234d9a99` | `docs/guide/status.md`, the Speed table's six timings | MIT or Apache-2.0, [`LICENSE-psh-MIT`](../../tests/shell/LICENSE-psh-MIT), [`LICENSE-psh-APACHE`](../../tests/shell/LICENSE-psh-APACHE) |
| `jb-tr-*`, `jb-sed` | just-bash 3.6.5 | `packages/just-bash/scripts/benchmark-text-allocation.js`, its four commands on its 1,048,481-byte input | Apache-2.0, [`LICENSE-just-bash-APACHE`](LICENSE-just-bash-APACHE) |
| `jb-find-*` | just-bash 3.6.5 | `packages/just-bash/src/commands/find/find.perf.test.ts`, eleven queries over its two generated trees | Apache-2.0 |
| every other case | Zembed | [`cases.txt`](cases.txt) | MIT or Apache-2.0 |

Neither project has other benchmarks at its pin. just-bash's remaining timing checks bound the preprocessing of pathological regular expressions (`src/commands/linear-scan.test.ts`), and its agent scenarios check output on inputs of a few lines. psh's `docs/guide/status.md` lists benchmarks against bash as not built yet.

The imported cases keep each project's commands and inputs. Three changes apply to all of them: the trees live under `/work/jb` instead of `/data` and `/project`, `find` output passes through `sort` because a native file system returns directories in no fixed order, and every result is compared with bash 5.3 instead of each project's own assertion.

## Fixture

[`fixture.blood`](../../src/apps/bench/fixture.blood) writes 1,455 files from a fixed seed: a TypeScript project of 384 source files in 24 modules, tests and docs, a 40,000-line log, 8,000 JSON events, 20,000 CSV rows, just-bash's text input and its two find trees. Every byte is ASCII.

## Method

- **One process per sample.** The runner spawns each script, times spawn to exit and reads CPU and peak RSS from `wait4`. Native bash, dash and psh run in a fresh copy of the fixture. The sandboxed shells read the same copy through a read-only backend (Zembed) or `OverlayFs` (just-bash) and keep edits in memory.
- **Script time.** Each host also reports its own time for creating the runtime and for the script. Native shells report spawn to exit, since the process is the shell.
- **Warm starts.** The `-warm` cases create a fresh runtime again in a process that already ran one and report the median of the later runs.
- **Checked results.** [`expected.txt`](expected.txt) holds the stdout length, SHA-256 and status of bash 5.3, which ran each case twice with equal results. A case that differs, or runs over 60 s, counts as failed, and the runner stops timing that shell on it.
- **Rotation.** Each round rotates the first shell by round and case.
- **Uphill.** `bench shells --metrics yes` runs Zembed's native host on the 17 `metric` cases.
