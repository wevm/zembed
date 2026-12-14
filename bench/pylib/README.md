# Python workload comparison

Each target runs the same source in a fresh job. The small programs measure startup.
`--scaled` adds four programs that spend most of their work inside the library.

| Operation | Small | Scaled |
| --- | --- | --- |
| JSON | [Two integers](json.py) | [Round trip 255 records and a null](records.py) |
| NumPy | [Two products](dot.py) | [32 dot products on two 4,096-element lists](vectors.py) |
| pandas | [Three rows](group.py) | [2,048 rows, two labels and two value columns](rows.py) |
| Matplotlib | [Three points](plot.py) | [384 points in one SVG path](line.py) |

## The larger programs expose the primitive costs

Callgrind 3.24 counted instructions for ten sessions on x86-64 with Zig 0.17.1 ReleaseSafe.
Both revisions used the same driver. The profiles used `-mcpu=x86_64` without stripping symbols.
The CPU timings use the stripped host build instead.

| Program | Instructions at `f62e7a5` | After | Main saving |
| --- | ---: | ---: | --- |
| Records | 23,056,173 | 11,969,753 | Borrow strings and copy ASCII runs |
| Vectors | 74,530,174 | 29,915,774 | Move promotion and shape checks outside the dot loop |
| Rows | 35,939,314 | 10,911,484 | Count repeated labels instead of sorting every row |
| Line | 10,376,229 | 3,750,099 | Format the frame at compile time and round coordinates directly |

Small dot, group and JSON instruction counts moved by less than 1%. Small plot fell 17%.
The driver grew from 560,864 to 562,768 bytes and the optimized module from 161,467 to 162,364 bytes.

## Warm CPU fell on all four larger programs

Each cell shows median CPU in microseconds per session, before and after.
The [five rounds](steady.json) time 2,000 fresh jobs after 50 warmup jobs in each process.
All runs use CPU 0 on one 2.60 GHz Xeon. Target order reverses each round.

| Program | Native | Wasm in Node |
| --- | ---: | ---: |
| Records | 182.97 → 77.51 | 469.39 → 256.78 |
| Vectors | 553.77 → 254.20 | 616.41 → 287.21 |
| Rows | 316.09 → 75.41 | 456.64 → 225.97 |
| Line | 65.18 → 27.91 | 159.55 → 90.82 |

Cold costs did not always fall. Native dot rose from 1.514 to 1.757 ms and line from 1.331 to 1.383 ms.
Wasm dot, group, JSON and line also rose. Wasm vectors peaked at 64,500 KiB, up from 61,716 KiB.

## CPython still wins JSON against Node

The [three matched rounds](scaled.json) include both revisions and both references.
Each cell reports medians: **cold CPU ms / cold peak RSS KiB / warm CPU µs per job**.
Warm clocks cover jobs 51 through 100. Raw samples include wall times and the 10- and 50-job process totals.

| Program | Native | Wasm in Node | CPython | Nanocode CLI |
| --- | ---: | ---: | ---: | ---: |
| JSON | 1.346 / 4116 / 3.01 | 30.102 / 48956 / 12.50 | 24.335 / 11616 / 19.64 | 65.154 / 29684 / 83.59 |
| Dot | 1.632 / 4056 / 2.96 | 35.149 / 48956 / 131.52 | 83.541 / 26252 / 19.83 | 271.754 / 50092 / 73.63 |
| Group | 1.696 / 4056 / 4.74 | 34.100 / 48952 / 50.16 | 280.021 / 70224 / 903.38 | 856.588 / 140032 / 5684.04 |
| Plot | 1.313 / 4056 / 5.41 | 35.590 / 48952 / 110.48 | 498.501 / 70772 / 59740.35 | 1433.090 / 107352 / 258063.32 |
| Records | 1.774 / 4056 / 77.03 | 66.217 / 58408 / 443.68 | 24.716 / 11516 / 193.30 | 70.447 / 29844 / 538.32 |
| Vectors | 2.149 / 4116 / 254.08 | 87.379 / 63740 / 336.22 | 101.142 / 26572 / 10875.02 | 321.745 / 51824 / 98913.62 |
| Rows | 1.659 / 4056 / 71.23 | 37.024 / 52852 / 496.12 | 277.780 / 70216 / 1630.45 | 872.733 / 141180 / 14308.80 |
| Line | 1.610 / 4056 / 27.44 | 35.679 / 48952 / 291.40 | 507.580 / 80160 / 70552.23 | 1291.010 / 107320 / 276601.22 |

Node lost both cold JSON runs and warm records to CPython. Warm dot lost to both references.
Node used more memory than CPython for JSON and dot at both sizes. SVG compares different renderers and storage costs.

Short runs varied. Against the baseline, warm Wasm rows rose from 490.02 to 496.12 µs and dot from 82.78 to 131.52 µs.
Warm Wasm JSON and native plot also rose. The longer sample reversed those four results.

Nanocode measured 73,117,816 bytes and CPython 6,832,784 bytes before packages.
The initial font cache warmup reported no writable fontconfig cache. Every process passed output validation.

## Earlier measurements included TypeScript startup

Each cell reports **cold median CPU in ms / peak RSS in KiB** from the original [run](matched.json). Five rounds on one
2.60 GHz Xeon vCPU produced 240 successful batches. The p95 is the maximum of five.
Other cores ran builds during part of the sample. The VM exposed no hardware counters.

| Program | Native | Wasm in Node | CPython | Nanocode CLI |
| --- | ---: | ---: | ---: | ---: |
| JSON | 1.582 / 3,732 | 90.804 / 66,960 | 25.226 / 11,376 | 74.071 / 30,140 |
| Dot | 1.610 / 3,732 | 82.937 / 67,000 | 86.258 / 26,184 | 310.401 / 50,272 |
| Group | 1.641 / 3,732 | 86.465 / 66,960 | 326.296 / 69,904 | 999.779 / 140,376 |
| Plot | 1.635 / 3,732 | 85.442 / 65,812 | 541.717 / 70,692 | 1,611.539 / 107,416 |

Node also uses more memory for dot than either reference. The CPython and Nanocode
warm dot CPU estimates turn negative at 50 sessions. At ten sessions the native group
and Wasm JSON estimates also turn negative. This method cannot rank those costs.
The worker and launcher do different work on plots, so the plot row measures whole
programs rather than equivalent renderers.

## Reproduce the measurements

Use Linux, Zig 0.17.1, Node 26.13.1 and CPython 3.13.5. Build the
[Nanocode reference](https://github.com/nanocodexyz/nanocode/tree/3bd6e6f9e1b4343e962145e738f57ea18c12ac04)
with `cargo build --locked --release -p nanocode-python-cli` in that checkout.
Set `NANOCODE` to its absolute `target/release/nanocode-python` path.

```sh
# Build the same driver against both revisions.
b=bench/pylib
out=zig-out/pylib
mkdir -p "$out"
uv venv --python 3.13.5 "$out/venv"
py=$out/venv/bin/python
uv pip install --python "$py" -r "$b/requirements.txt"
zig build-exe "$b/measure.zig" -OReleaseSafe -fstrip -fsingle-threaded -femit-bin="$out/measure"
git worktree add --detach ../original f62e7a5
build() {
  zig build-exe -OReleaseSafe -fstrip --dep python_vm -Mroot="$b/candidate.zig" \
    -OReleaseSafe -Mpython_vm="$2/src/python/root.zig" -femit-bin="$out/$1"
  zig build-exe -target wasm32-freestanding -OReleaseSmall -rdynamic -fno-entry \
    --dep python_vm -Mroot="$b/candidate.zig" -target wasm32-freestanding -OReleaseSmall \
    -Mpython_vm="$2/src/python/root.zig" -femit-bin="$out/$1.wasm"
  wasm-opt --all-features -Oz --strip-debug --strip-producers "$out/$1.wasm" \
    -o "$out/$1.min.wasm"
}
build before ../original
build after .
"$py" -I "$b/bench.py" "$out/after" "$out/after.min.wasm" --candidate-only \
  --baseline "$out/before" "$out/before.min.wasm" --scaled --warm 2000 \
  --rounds 5 --cpu 0 > "$out/steady.json"
"$py" -I "$b/bench.py" "$out/after" "$out/after.min.wasm" --nanocode "$NANOCODE" \
  --baseline "$out/before" "$out/before.min.wasm" --scaled --warm 50 \
  --rounds 3 --cpu 0 --uphill "$out/scaled.metrics" > "$out/scaled.json"
```

## Read the samples

Raw samples include hashes, package versions, CPU, peak RSS, elapsed time,
nearest-rank p50 and p95, and Uphill inputs. Each round shuffles the workload and
batch pairs with seed 42 and alternates target order.

One session starts a new process after a cache warmup. Ten and fifty repeat the source
in fresh globals in one process. Reference modules stay warm. Each Zig job resets its VM.
`--warm N` runs another process for 50 untimed sessions and then measures N sessions
with process CPU and monotonic clocks. V8 can still compile during the timed batch.

The Linux launcher measures fork through exit with `CLOCK_MONOTONIC` and `wait4`.
Node startup and Wasm compilation count. Both revisions use the same JavaScript launcher
to exclude the TypeScript loader. Candidate executables embed the
scripts. References read them once. Each child validates results. A mismatch stops the run.

Reference plots include ticks and labels and use a temporary file. Zig checks the SVG
coordinates in a pending write and acknowledges it in memory. This excludes storage cost.
The [worker comparison](../../specs/python/010-library/dst/compare.py) checks geometry against CPython.

The Nanocode CLI uses RustPython with process files. It does not exercise the embedded shell
adapter. The VM drivers measure neither the full SDK nor persistent jobs. These measurements
cannot qualify a switch for recovery, concurrent jobs or package data.

## Size includes different capabilities

The integrated VM and library at `ff7c136` produce a 543,040-byte driver and a
149,580-byte optimized Wasm module. Package selection changes imports, not binary size. The style compiles into
both targets. No separate data file ships.

The Nanocode executable measures 73,463,864 bytes and covers more operations and data.
CPython sizes count the interpreter and installed distributions separately. The driver
counts files from distribution records once per inode. It excludes symlinks, system
libraries and the system standard library. The Wasm size excludes Node.
