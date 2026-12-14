# Reproduce the shell and Python tables

Run `python3 -I bench/python/tables.py` from the root to rebuild [shell](../shell/programs.md),
[Python](programs.md) and [libraries](../pylib/programs.md) from the archives.
The measurements use Zembed `7c616a0ae1bbe2e45312d3496bbd5ef82621b2a8` with this benchmark patch.

The Linux 6.1.190+ x86-64 orb reported a 2.60 GHz Xeon, four vCPUs and a 6 GiB workload limit.
Each driver runs alone on CPU 2. The fleet shares that CPU. No process count implies parallel speedup.

## Build both sides

Use Zig 0.17.1, Binaryen 133, GCC 14.2 with static libc, Rust 1.100.1, Node 26.13.1,
CPython 3.13.5, `uv` and GNU coreutils. Start in a fresh checkout. Reruns replace the archives.

```sh
# Build the two standalone Nanocode controls from the same revision.
set -eu
pin=3bd6e6f9e1b4343e962145e738f57ea18c12ac04
git clone --depth 1 --no-checkout https://github.com/nanocodexyz/nanocode.git ../nano-ref
git -C ../nano-ref fetch --depth 1 origin "$pin"
git -C ../nano-ref checkout --detach "$pin"
export SHIPPY_REMOTE_BUILD=0 SHIPPY_EXEC=local CARGO_BUILD_JOBS=3
export CARGO_TARGET_DIR=$(realpath ..)/target
cargo +1.100.1 build --release --locked -p nanocode-python-cli --manifest-path ../nano-ref/Cargo.toml
cargo +1.100.1 build --release --locked -p psh --bin psh \
  --manifest-path ../nano-ref/crates/patches/psh/Cargo.toml
mkdir -p ../shell-results
strip -o ../shell-results/psh "$CARGO_TARGET_DIR/release/psh"

# Build the candidates and Linux launchers.
zig build shell-probe python bench-python-files -Doptimize=ReleaseSafe -Dstrip
zig build-exe bench/python/run.zig -O ReleaseSmall -femit-bin=../pybench
b=bench/pylib
out=zig-out/pylib
uv venv --python /usr/bin/python3 "$out/venv"
uv pip install --python "$out/venv/bin/python" -r "$b/requirements.txt"
zig build-exe "$b/measure.zig" -OReleaseSafe -fstrip -fsingle-threaded -femit-bin="$out/measure"
zig build-exe -OReleaseSafe -fstrip --dep python_vm -Mroot="$b/candidate.zig" \
  -OReleaseSafe -Mpython_vm=src/python/root.zig -femit-bin="$out/after"
zig build-exe -target wasm32-freestanding -OReleaseSmall -rdynamic -fno-entry \
  --dep python_vm -Mroot="$b/candidate.zig" -target wasm32-freestanding -OReleaseSmall \
  -Mpython_vm=src/python/root.zig -femit-bin="$out/after.wasm"
wasm-opt --all-features -Oz --strip-debug --strip-producers "$out/after.wasm" -o "$out/after.min.wasm"
```

## Run serially

```sh
# Use the same shell as the build. Keep other workloads off the machine.
rust=$CARGO_TARGET_DIR/release/nanocode-python
bin=$PWD/zig-out/bin
taskset -c 2 python3 bench/shell/run.py --name serial
taskset -c 2 python3 bench/shell/run.py --workspace --name workspace
for name in serial workspace; do
  gzip -nc ../shell-results/$name.jsonl > bench/shell/$name-7c616a0.jsonl.gz
done
env -i PATH=/usr/bin:/bin UPHILL_METRICS=../measurements.txt timeout 120 \
  taskset -c 2 ../pybench /usr/bin/python3 "$rust" "$bin/zembed-python" > bench/python/cli-7c616a0.csv
env -i PATH=/usr/bin:/bin UPHILL_METRICS=../measurements.txt timeout 120 \
  taskset -c 2 ../pybench /usr/bin/python3 "$rust" "$bin/python-files" --files \
  > bench/python/files-7c616a0.csv
{
  echo name,bytes,sha256
  for f in /usr/bin/python3 "$rust" "$bin/zembed-python" "$bin/python-files" ../pybench; do
    echo "$(basename "$f"),$(stat -Lc %s "$f"),$(sha256sum "$f" | cut -d' ' -f1)"
  done
} > bench/python/binaries.csv
"$out/venv/bin/python" -I "$b/bench.py" "$out/after" "$out/after.min.wasm" \
  --nanocode "$rust" --scaled --rounds 4 --cpu 2 > "$b/libraries-7c616a0.json"
python3 -I bench/python/tables.py
```

Shell rotates all four subjects for 31 rounds after round zero. Python rotates three subjects
over seven rounds and reverses the pair order each round. Libraries rotate all four subjects
through every position. Tables average the middle two library observations. Uphill uses the lower one.

The [shell](../shell/README.md), [Python](README.md) and [library](../pylib/README.md) drivers
check expected results, not full language compatibility. Native library jobs use embedded sources.
The controls read those same scripts once per process. Node includes Wasm compilation.

Sizes count executable or module bytes, without shared libraries, external commands or Node.
CPython distribution sizes overlap. Each includes its own dependencies. Zembed supplies narrow
operations on integer lists and string labels. Nanocode embeds a broader library set.
