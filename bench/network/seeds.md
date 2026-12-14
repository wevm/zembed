# Nanocode Git and workspace crash seeds

Run from zembed with a clean `../nano` at `3bd6e6f9e1b4343e962145e738f57ea18c12ac04`.
The [runner](seeds.py) uses Cargo offline with two build jobs and Nanocode's vendored sources.
The first build compiles the embedded Python extensions and needs a C and C++ toolchain.

```sh
# Run both judges and their negative controls on seeds 0 through 31.
PATH=$HOME/.cargo/bin:$PATH python3 -B bench/network/seeds.py
```

The [driver](../../tests/network/seeds.rs) imports `bin/nanocode-sim/src/gitremote.rs` and
`workspacecrash.rs` directly. It calls their `judge` and `report` functions on one worker.
Each judge reruns a successful seed and compares digests. Counts cover the first pass only.

The full `cargo build --locked --offline -j2 -p nanocode-sim` needs `rusqlite`, which the
offline cache and `vendor/cargo` lack. A temporary manifest skips unrelated scenarios and the CLI.
The simulated host uses an in-memory Git origin and synthetic credentials, not external requests.

This gate checks Nanocode, not zembed. It does not compare SDK behavior, run a real server,
or kill a process. The workspace store simulates a crash before or after a commit.

## Results on Linux x86_64

The command exited 0 with Cargo 1.100.1 at zembed `cb42f62`. The driver uses Rust's default
allocator rather than the CLI's allocation counter. It collects no timing or memory scores.

| Scenario | Clean seeds passed | Planted fault | Seeds that caught it |
| --- | ---: | --- | ---: |
| `git_remote` | 32/32 | `stale_tracking` | 8/32 |
| `workspace_crash` | 32/32 | `tracking_ref_torn` | 21/32 |

`GitRemoteStats` reported 32 clones, 56 fetches, 37 pulls, 43 pushes, 14 rejected pushes and
32 bad packs. The stale tracking control left `origin/main` behind the server after fetch.

`WorkspaceCrashStats` reported 1,248 commits, 105 crashes before commit, 119 after and
224 resumes. All 32 seeds reached the push crash point. The torn write control left a tracking
ref with neither the old nor the new commit.

The two writers shared a view in 19 seeds and used separate views in 13.
They acknowledged all 338 tokens. These figures cover only the clean seeds.
