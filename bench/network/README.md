# Network benchmarks

## Network programs

The [Node comparison](programs.md) and [native Zig comparison](native.md) rank separate runs.
Each measures `Os.command.exec` against installed curl, GNU Wget and Git.
Every sample starts one process for one command.

The Node run loads Node, the bundled driver, the jobs and network Wasm modules, and a fresh SQLite
journal. The installed commands skip SDK policy and journaling.

All clients use one HTTP/1.1 connection to the same IPv4 loopback listener with `Host: local.test`.
The SDK transport maps its approved HTTPS origin to this socket. No client pays for TLS or DNS.
These cold runs measure neither a resident SDK nor planner overhead.

- **GET.** Both SDK commands and both download clients print the same 32,768 binary bytes.
- **POST.** Both curl clients read the same file inside the timer. The SDK passes its bytes to
  `--data-binary @-`. The server checks all 256 byte values repeated 128 times before it replies.
- **Git packets.** The SDK `git ls-remote` prints the raw v0 advertisement, as curl and wget do
  for the same discovery URL. This command does not select refs.
- **Git heads.** The SDK driver selects heads inside the timer. Native `git ls-remote --heads`
  uses protocol v0. Local Git supplies the expected refs independently.

The [fixture](fixture.mjs) checks the request count, method, host, path, body, HTTP 200 and exact
stdout. The [meter](measure.zig) requires exit zero. The driver checks job status and code.
After exit, the runner checks quota use, hop, response status and every saved byte.

The meter times spawn through wait and reports client CPU and peak RSS from Linux `wait4`.
Git CPU includes its helper. RSS tracks the largest process, not concurrent memory across a tree.
File sizes exclude shared libraries and SQLite data. The raw rows list journal bytes separately.

Run from the root on idle Linux with Node 26. Use distinct physical cores for the fixture and client.
The runner rotates client order and reverses each cycle. It emits samples only after all checks pass.

```sh
# Build the two shipped modules, the meter and the SDK driver.
set -e
zig build wasm-net wasm-jobs
mkdir -p .zig-cache/network
zig build-exe bench/network/measure.zig -O ReleaseSafe -fstrip -femit-bin=.zig-cache/network/meter
bun build bench/network/sdk.mjs --target=node --outfile=zig-out/bin/program.mjs

# Pin the fixture to CPU 0 and the clients to CPU 2 for 24 rounds.
taskset -c 0 node bench/network/programs.mjs 24 2 > bench/network/programs.jsonl

# Regenerate the table from the samples alone.
node bench/network/programs.mjs --report < bench/network/programs.jsonl > bench/network/programs.md
```

## Native Zig SDK

The [Zig driver](native.zig) registers one program through `Os.createLite` and runs it to exit.
Its host uses `std.http.Client` instead of Node HTTP on the same loopback fixture.
Neither SDK delegates commands to installed programs. The Git heads case includes packet selection.

Both SDKs create a fresh SQLite journal with WAL and `synchronous=FULL`.
Zig links system SQLite through `Net.Sqlite`. Node uses `node:sqlite`.
Both commit the claim and outcome. The runner reopens each database after exit.
The installed commands skip these writes.

The [native table](native.md) includes fresh CLI samples from the same rotation as the Zig driver.
The driver size excludes shared SQLite and libc. Node runs the fixture and meter orchestration only.
Install SQLite development files and `pkg-config` before this run.

```sh
# Build the stripped ReleaseSafe driver and meter from the repository root.
set -e
mkdir -p .zig-cache/network
zig build-exe bench/network/measure.zig -O ReleaseSafe -fstrip -femit-bin=.zig-cache/network/meter
zig build --build-file bench/network/build.zig \
  --cache-dir "$PWD/.zig-cache/network/cache" -p "$PWD/zig-out"

# Pin the fixture and clients to separate cores. Keep the Node samples intact.
taskset -c 0 node bench/network/programs.mjs 24 2 --native > bench/network/native.jsonl
node bench/network/programs.mjs --report < bench/network/native.jsonl > bench/network/native.md
```

## HTTPS planner controls

For the scoped SDK with SQLite and the pinned reference shell, use the
[binary POST and Git comparison](matched.md). The [ledger comparison](ledger.md) measures
fresh claims and replay under contention. The controls below isolate the planner instead.

This comparison measures the cost of adding Zig request planning to Node HTTPS.
`direct` takes a fixed GET request. `zig` plans the same request through `zembed-net.wasm`
on each call, including JSON conversion, buffer allocation and release, and policy checks.
Both use the same Node client and response checks.

`curl` runs the installed curl executable once per batch with one URL argument per GET.
It does not use the planner. The `zig` row parses curl arguments but never launches curl.
The curl comparison includes different runtimes, argument handling, TLS stacks and HTTP clients.
Only `direct` versus `zig` isolates planner overhead.

No client runs a cell, shell, SDK, journal, external DNS lookup, redirect or internet request.
These figures do not describe production network latency.

## Measurements on the shared Linux orb

Each pair lists p50 / p95 for 30 batches. All 450 batches passed.
Wall times include scheduling delays, especially at p95.
Treat these samples as observations, not latency budgets.

| Batch | Client | Wall ms | CPU ms | Peak RSS KiB | Million TSC ticks |
| --- | --- | ---: | ---: | ---: | ---: |
| Cold 1 | curl | 8.943 / 13.046 | 8.574 / 12.716 | 14568 / 14744 | 20.569 / 30.005 |
| Cold 1 | direct | 48.154 / 56.735 | 51.794 / 61.066 | 58312 / 59212 | 110.751 / 130.488 |
| Cold 1 | zig | 50.518 / 57.064 | 55.164 / 62.390 | 60356 / 60904 | 116.188 / 131.245 |
| Cold 10 | curl | 10.135 / 13.704 | 9.349 / 13.145 | 14516 / 14716 | 23.310 / 31.515 |
| Cold 10 | direct | 56.385 / 68.410 | 62.290 / 77.745 | 59544 / 59852 | 129.683 / 157.340 |
| Cold 10 | zig | 58.824 / 67.758 | 65.022 / 73.190 | 61040 / 61368 | 135.292 / 155.841 |
| Cold 50 | curl | 13.744 / 15.425 | 11.785 / 12.368 | 14544 / 14752 | 31.609 / 35.476 |
| Cold 50 | direct | 67.688 / 81.136 | 75.858 / 89.220 | 60848 / 61292 | 155.680 / 186.611 |
| Cold 50 | zig | 74.653 / 84.993 | 87.460 / 98.545 | 68036 / 68736 | 171.697 / 195.481 |
| Warm 1 | direct | 0.486 / 0.607 | 0.551 / 0.719 | 59536 / 59764 | - |
| Warm 1 | zig | 0.547 / 0.891 | 0.611 / 0.867 | 60888 / 61272 | - |
| Warm 10 | direct | 3.668 / 5.488 | 3.763 / 6.281 | 59484 / 59760 | - |
| Warm 10 | zig | 4.105 / 5.230 | 4.305 / 4.833 | 60860 / 61156 | - |
| Warm 50 | direct | 17.353 / 20.058 | 19.340 / 22.332 | 61248 / 61644 | - |
| Warm 50 | zig | 21.392 / 25.029 | 29.231 / 32.916 | 68128 / 69320 | - |

The curl 8.14.1 executable occupied 321,880 bytes and Node 26.13.1 occupied 150,348,872 bytes.
These file sizes exclude shared libraries, including libcurl. They do not measure installation size.
The planner added 63,215 bytes raw or 28,863 bytes with gzip to the Node workload.

## Reproduce the samples

Run from the repository root on an idle Linux host with Zig, Binaryen, Node, curl and OpenSSL.
Use a multiple of six rounds for balanced client order. The run uses Zig 0.17.1 and Binaryen 133.

```sh
# Build the planner and replace the measurements from one run.
zig build wasm-net
: > bench/network/uphill.txt
UPHILL_METRICS=bench/network/uphill.txt node bench/network/run.mjs 30 > bench/network/samples.jsonl
```

The [samples](samples.jsonl) start with machine and module metadata, then summaries and raw batches.
The runner appends [Uphill inputs](uphill.txt) to `$UPHILL_METRICS` on success only.
`net-wasm` and `net-gzip` count extra planner bytes, raw and gzip level 9, not Node or host code.

## Read the comparison

The runner cycles through six cold client orders and alternates warm pairs.
Each batch uses one verified TLS connection to `local.test` with a fresh certificate per run.
Node's lookup and curl's `--connect-to` pin the same IPv4 loopback listener.
The server checks method, HTTP version, SNI, host, path and counts.

Each sequential HTTP/1.1 GET returns HTTP 200 and 1024 bytes of `a`.
Cold clients write the bodies to stdout. The parent checks all bytes after the process exits.
Warm Node clients check each response in memory instead.

- **Cold.** The [native meter](measure.zig) times each client from spawn through wait.
  The OS reports CPU and peak RSS for that process. The server and file caches persist.
- **Warm.** Each fresh Node client primes its connection and runtime with ten requests.
  Only the next 1, 10 or 50 requests count toward wall time and CPU.
  Curl offers no matching in-process CPU interval, so it has no warm row.
- **Resources.** Peak RSS includes the runtime and warmup. It does not measure live planner memory.
  CPU sums user and system time across client threads. Neither metric includes the server or meter.
- **Percentiles.** Each p50 and p95 uses nearest rank across successful batches, not individual GETs.
  `net-wall` and `net-cpu` use milliseconds. `net-rss` converts KiB to bytes for Uphill.
  `net-errors` counts failed batches. Any client failure causes a nonzero exit.
- **Timestamp counter.** On x86-64 the meter reads fenced `RDTSC` around spawn and wait.
  These elapsed ticks include scheduling and I/O waits, not just client execution.
  They track wall time, not PMU cycles, and may reflect a virtual clock.
- **Hardware events.** When `perf stat` works, a separate cold pass measures whole client processes.
  Raw rows retain counter diagnostics. Summaries omit events without counts across all samples.
  `perfUnavailable` records a failed probe. This orb lacks `perf` and a CPU PMU device.
