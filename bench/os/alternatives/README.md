# A smaller JavaScript host still trails Nano for one owner

Keep Node as the reference. Bun cut process peak RSS from 76.88 to 40.76 MB with the
JIT off, but Nano used 38.90 MB and finished both passes almost six times faster.
For larger fleets, try Bun with the JIT on and more fast Wasm memory slots.

This separate Linux experiment runs [the unchanged worker](../wasm.mjs) at `7c616a0`
through the compiled TypeScript SDK. It changes no scores. Every JavaScript host
passed `check` and both passes returned `42/42B`. Nano has no `check` mode.

## One owner pays for the runtime

[Raw samples](samples.csv) cover 11 empty evaluations per runtime configuration and 15 one-owner pairs per host,
one process at a time in rotating order on four 2.60 GHz Xeon vCPUs.
Medians use decimal MB and milliseconds. Empty runs evaluate `0` and measure a separate baseline.

| Host | Empty wall / MB | First output | Pair wall / CPU | Process peak MB | Cold wall | Warm wall / CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Node 26.13.1 | 29.41 / 43.45 | 113.43 | 123.25 / 173.32 | 76.88 | 54.08 | 3.10 / 7.09 |
| Nano `3bd6e6f9` | n/a | 36.98 | 43.64 / 42.81 | 38.90 | 32.74 | 5.26 / 5.10 |
| Bun 1.4.4 | 3.94 / 11.91 | 71.85 | 83.87 / 161.15 | 65.22 | 39.49 | 7.29 / 14.61 |
| Bun slots | 4.27 / 12.05 | 81.75 | 91.45 / 189.32 | 57.61 | 42.52 | 6.44 / 12.81 |
| Bun small | 3.36 / 11.94 | 192.14 | 251.08 / 286.67 | 40.76 | 141.37 | 56.79 / 58.12 |
| Deno 2.9.9 | 22.37 / 30.63 | 103.64 | 113.59 / 194.19 | 74.92 | 52.00 | 3.67 / 4.52 |
| Deno compiled | n/a | 100.35 | 110.22 / 188.00 | 75.56 | 54.24 | 3.64 / 5.30 |

First output spans launcher startup through the first readable bytes on the worker pipe.
It includes the first turn, output buffering and parent scheduling. Node uses the official
`--experimental-wasm-custom-descriptors` flag.

Pair time spans fork through exit, including SDK load, Wasm compilation, both passes and teardown.
The [launcher](../../pylib/measure.zig) measures elapsed time, CPU and peak RSS with a monotonic clock and `wait4`.
These are serial pairs, distinct from the official concurrent burst.

The worker starts its cold clock after the first three module compilations and before owner creation.
Warm includes the log reset. The worker reports peak RSS through each pass separately.
The process peak also includes close and exit. No row subtracts runtime costs.

## JSC needs enough fast memory slots

Both Bun variants use `--smol`, `MIMALLOC_PURGE_DELAY=0` and `BUN_JSC_maxNumWasmFastMemories=512`.
Small also sets `BUN_JSC_useJIT=false`. The slot limit affects virtual address reservations.
RSS measures resident pages only. These JSC settings can change across Bun releases.

With only the slot count changed, two ten-owner small runs at the default eight slots
peaked at 1,227.49 and 1,227.23 MB. At 512 slots both peaked at 60.63 MB.
The eight-slot 50-owner probe exited 137. The larger comparisons omit stock Bun.

Three rounds per fleet give these exploratory medians for the whole fleet.
At 50 owners the JIT variant beat Nano on warm wall and CPU, but cold resume took 34.71 vs 25.92 ms.

| Host | Owners | Pair wall / CPU | Process peak MB | Warm wall / CPU |
| --- | ---: | ---: | ---: | ---: |
| Node | 10 | 239.56 / 397.06 | 102.39 | 28.26 / 68.70 |
| Nano | 10 | 315.09 / 322.70 | 82.15 | 49.30 / 47.31 |
| Bun slots | 10 | 186.49 / 382.89 | 84.54 | 28.65 / 42.28 |
| Bun small | 10 | 1738.98 / 1826.59 | 60.71 | 541.63 / 547.27 |
| Node | 50 | 571.88 / 1077.13 | 189.54 | 116.26 / 235.56 |
| Nano | 50 | 1481.11 / 1463.51 | 264.36 | 259.60 / 251.82 |
| Bun slots | 50 | 560.13 / 949.97 | 174.51 | 125.09 / 176.75 |
| Bun small | 50 | 8031.37 / 8261.30 | 148.10 | 2677.55 / 2708.55 |

## Packaging the worker did not remove compilation

The four Wasm modules total 1,593,537 bytes. The SDK JavaScript totals 197,144 bytes
and the worker adds 5,377. Node takes 150,348,872 bytes, Bun 107,308,936,
Deno 99,346,168 and the standalone Nano comparison 100,768,184. These exclude system libraries.

Deno compiled a 111,998,136-byte V8 executable with the SDK and modules inside.
The first build took 1.27 s including download, 0.94 s CPU and 259.35 MB peak RSS.
It still runs `WebAssembly.compile` at startup. No native translation of the guests counts here.

Deno QuickJS produced 65,103,008 bytes but rejected the Python module with `unknown value type`.
Bun bytecode produced 112,699,568 bytes but resolved `import.meta.url` to the wrong asset location.
Neither failure contributes a timing row.

## Reproduce the comparison

Use the [worker setup](../README.md) for Zig 0.17.1, TypeScript 7.0.2 and Nano.
Place the listed JavaScript runtimes on `PATH`. Set `NANO` to the pinned `target/zembed-os/programs`.

```sh
# Run from the repository root with the four Wasm files and dist in place.
zig build-exe bench/pylib/measure.zig -OReleaseSafe -fstrip -fsingle-threaded \
  -femit-bin=zig-out/measure
/usr/bin/time -v deno compile --engine v8 -A --include bindings/ts/dist \
  --include zig-out/bin/zembed-cell.wasm --include zig-out/bin/zembed-sh.wasm \
  --include zig-out/bin/zembed-python.wasm -o zig-out/alt-v8 bench/os/wasm.mjs
python -I bench/os/alternatives/compare.py "$NANO" > zig-out/alt.csv
```

The [runner](compare.py) starts each child with only the listed environment settings.
It captures stdout in a pipe and rejects stderr, missing passes, incorrect answers
and changes to snapshot length. Snapshot sizes apply only to this revision.
