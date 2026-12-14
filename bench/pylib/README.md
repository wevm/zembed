# Python workload comparison

Four programs exercise [JSON](json.py), [NumPy](dot.py), [pandas](group.py) and
[Matplotlib](plot.py). Each target runs the same source. These are tiny workloads,
not measures of general compatibility or sustained throughput on large inputs.

## Native starts fastest, Node loses on JSON

Each cell reports **cold median CPU in ms / peak RSS in KiB**. Five rounds on one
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
# Build both drivers in a checkout with the library and VM together.
b=bench/pylib
out=zig-out/pylib
mkdir -p "$out"
uv venv --python 3.13.5 "$out/venv"
py=$out/venv/bin/python
uv pip install --python "$py" -r "$b/requirements.txt"
zig build-exe "$b/measure.zig" -OReleaseSafe -fstrip -fsingle-threaded -femit-bin="$out/measure"
zig build-exe -OReleaseSafe -fstrip --dep python_vm -Mroot="$b/candidate.zig" \
  -OReleaseSafe -Mpython_vm=src/python/root.zig -femit-bin="$out/candidate"
zig build-exe -target wasm32-freestanding -OReleaseSmall -rdynamic -fno-entry \
  --dep python_vm -Mroot="$b/candidate.zig" -target wasm32-freestanding -OReleaseSmall \
  -Mpython_vm=src/python/root.zig -femit-bin="$out/candidate.wasm"
wasm-opt --all-features -Oz --strip-debug --strip-producers "$out/candidate.wasm" \
  -o "$out/candidate.min.wasm"
"$py" -I "$b/bench.py" "$out/candidate" "$out/candidate.min.wasm" --nanocode "$NANOCODE" \
  --rounds 5 --cpu 0 --uphill "$out/matched.metrics" > "$out/matched.json"
```

## Read the samples

[Raw samples](matched.json) include hashes, package versions, CPU, peak RSS, elapsed time,
nearest-rank p50 and p95, and [Uphill inputs](matched.metrics). Each round shuffles the
twelve workload and batch pairs with seed 42 and alternates target order.

One session starts a new process after a cache warmup. Ten and fifty repeat the source
in fresh globals in one process. Reference modules stay warm. Each Zig job resets its VM.
Warm estimates subtract the independent one-session run and divide by the extra sessions.
Noise can make estimates negative.

The Linux launcher measures fork through exit with `CLOCK_MONOTONIC` and `wait4`.
Node startup, type stripping and Wasm compilation count. Candidate executables embed the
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
