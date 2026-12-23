# Zembed benchmarks

Each row compares Zembed with the fastest rival on that workload. The rival is 100%, and the last column gives Zembed's factor. A result counts only when its output matched the reference before timing.

[JavaScript](#javascript) · [File system](#file-system) · [Shell](#shell) · [Python](#python) · [Notes](#notes)

One Linux 6.1 x86-64 machine ran every section: an Intel Xeon at 2.60 GHz with four virtual CPUs, pinned with `taskset`, on 23 December 2026 at Zembed [`e75ca42`](https://github.com/wevm/zembed/commit/e75ca422ca210c3142257baaadc0e485abf5715e). The shell section ran on the same machine type on 17 December at [`6dd6518`](https://github.com/wevm/zembed/commit/6dd6518c).

## JavaScript

Rivals: djs `21eda41a` · QuickJS `1febd3c` · Ibex `97a44c3`. 29 scripts, 12 fresh processes each, outputs checked.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| djs | 3.57× faster, 29 of 29 | 4.25× less, 29 of 29 | 1.81× smaller, 28 of 29 |
| Ibex | 3.65× faster, 28 of 29 | 4.40× less, 28 of 29 | 3.74× smaller, 29 of 29 |
| QuickJS | 2.69× faster, 28 of 29 | 3.21× less, 28 of 29 | 1.45× smaller, 28 of 29 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 837 µs | 1.24 ms · QuickJS | **1.49× faster** |
| 3 million loop iterations | 1.35 ms | 70.1 ms · Ibex | **52.05× faster** |
| Function calls | 5.61 ms | 5.89 ms · QuickJS | **1.05× faster** |
| 40,000 JSON rows | 24.8 ms | 32.4 ms · Ibex | **1.30× faster** |
| Match and replace | 10.2 ms | 10.7 ms · djs | **1.05× faster** |
| Join, split and search strings | 16.2 ms | 17.1 ms · QuickJS | **1.05× faster** |
| Fill a Map and sort its objects | 172 ms | 263 ms · QuickJS | **1.53× faster** |
| 50,000 promise waits | 8.31 ms | 15 ms · djs | **1.81× faster** |
| Search a log line 1,000 times | 6.39 ms | 27.6 ms · djs | **4.31× faster** |
| Keep 100,000 objects live | 15.4 ms | 18.4 ms · Ibex | **1.20× faster** |
| Touch one 16 MiB buffer | 7.09 ms | 8.86 ms · QuickJS | **1.25× faster** |
| Rotate 160 batches of 5,000 objects | 183 ms | 93.9 ms · Ibex | 1.95× slower |
| Cycle through 64 buffers | 38.7 ms | 50.3 ms · Ibex | **1.30× faster** |

<details><summary>CPU time and peak RSS</summary>

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 468 µs | 1.1 ms · QuickJS | **2.35× less** |
| 3 million loop iterations | 735 µs | 69.9 ms · Ibex | **95.06× less** |
| Function calls | 5.17 ms | 5.74 ms · QuickJS | **1.11× less** |
| 40,000 JSON rows | 24.3 ms | 32.2 ms · Ibex | **1.33× less** |
| Match and replace | 9.7 ms | 10.5 ms · djs | **1.08× less** |
| Join, split and search strings | 15.7 ms | 16.9 ms · QuickJS | **1.07× less** |
| Fill a Map and sort its objects | 172 ms | 262 ms · QuickJS | **1.52× less** |
| 50,000 promise waits | 7.77 ms | 14.8 ms · djs | **1.91× less** |
| Search a log line 1,000 times | 5.7 ms | 27.1 ms · djs | **4.76× less** |
| Keep 100,000 objects live | 14.2 ms | 18 ms · Ibex | **1.27× less** |
| Touch one 16 MiB buffer | 6.42 ms | 8.29 ms · QuickJS | **1.29× less** |
| Rotate 160 batches of 5,000 objects | 181 ms | 93.3 ms · Ibex | 1.94× more |
| Cycle through 64 buffers | 37.8 ms | 49.8 ms · Ibex | **1.32× less** |

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 2.14 MiB | 3.9 MiB · QuickJS | **1.82× smaller** |
| 3 million loop iterations | 2.15 MiB | 3.96 MiB · QuickJS | **1.85× smaller** |
| Function calls | 2.15 MiB | 3.93 MiB · QuickJS | **1.83× smaller** |
| 40,000 JSON rows | 5.03 MiB | 5.26 MiB · QuickJS | **1.04× smaller** |
| Match and replace | 4.78 MiB | 5.41 MiB · QuickJS | **1.13× smaller** |
| Join, split and search strings | 6.97 MiB | 8.01 MiB · QuickJS | **1.15× smaller** |
| Fill a Map and sort its objects | 24.5 MiB | 24.8 MiB · QuickJS | **1.01× smaller** |
| 50,000 promise waits | 3.09 MiB | 3.93 MiB · QuickJS | **1.27× smaller** |
| Search a log line 1,000 times | 2.41 MiB | 4.08 MiB · QuickJS | **1.69× smaller** |
| Keep 100,000 objects live | 11.2 MiB | 12.7 MiB · djs | **1.14× smaller** |
| Touch one 16 MiB buffer | 18.2 MiB | 19.7 MiB · QuickJS | **1.08× smaller** |
| Rotate 160 batches of 5,000 objects | 10.3 MiB | 7.37 MiB · QuickJS | 1.40× larger |
| Cycle through 64 buffers | 20.2 MiB | 22 MiB · QuickJS | **1.09× smaller** |

</details>

| Snapshot with 20,000 live objects | Zembed | djs (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start, build and write | 16.8 ms | 21.0 ms | **1.25× faster** |
| Snapshot size | 306,507 B | 603,178 B | **1.97× smaller** |
| Restore and finish in a fresh process | 4.33 ms | 32.9 ms | **7.59× faster** |

| Stripped executable | Bytes |
| :--- | ---: |
| Zembed `zembed-cell` | **2,437,976** |
| QuickJS `qjs` | 2,887,960 |
| djs | 4,184,760 |
| Ibex | 11,897,736 |

[All medians](results.md) · [Raw samples](samples.csv) · [Method and builds](METHOD.md) · [Memory and CPU traces](#traces)

## File system

Rivals for JavaScript hosts: Node VFS (Node.js 26.15.1) · memfs 4.80.1 · just-bash 3.6.5 `InMemoryFs` · tmpfs through `node:fs`. Each is an in-memory file system a Node.js harness can hold in its own process, and tmpfs is the kernel's, with no sandbox. 7 fresh processes per backend, every read checked by SHA-256.

| Against | Operation time |
| :--- | ---: |
| Node VFS | 1.04× slower, 3 of 8 |
| memfs | 1.16× slower, 4 of 8 |
| just-bash | 3.64× faster, 2 of 4 |
| tmpfs | 2.98× faster, 6 of 8 |

| Operation | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read a 64 KiB file | 19.6 µs | 13.1 µs · Node VFS | 1.49× slower |
| Read an 8 MiB file | 3.25 ms | 1.36 ms · Node VFS | 2.38× slower |
| Replace a 64 KiB file | 11.3 µs | 15.1 µs · Node VFS | **1.34× faster** |
| Replace an 8 MiB file | 1.31 ms | 1.4 ms · Node VFS | **1.07× faster** |
| Append a 64 B line to a log | 5.42 µs | 3.23 µs · memfs | 1.68× slower |
| stat a file | 6.52 µs | 1.47 µs · just-bash | 4.42× slower |
| List 16 entries | 7.97 µs | 2.3 µs · Node VFS | 3.47× slower |
| Seed 1,457 files | 151 ms | 48.6 ms · Node VFS | 3.12× slower |

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Whole run, all operations | 402 MiB | 167 MiB · tmpfs | 2.41× larger |

**Native SDKs.** Zig reuses a caller buffer for reads, and Rust returns a new vector. Each SDK faces the library beside it in its language, 9 trials each.

| Zig SDK | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read 64 B | 134 ns | 151 ns · LatticeDB MemoryVfs | **1.12× faster** |
| Read 64 KiB | 3.33 µs | 3.68 µs · LatticeDB MemoryVfs | **1.11× faster** |
| Read 64 KiB, offset by 1 B | 3.44 µs | 4.05 µs · LatticeDB MemoryVfs | **1.18× faster** |
| Append 64 B | 114 ns | 275 ns · LatticeDB MemoryVfs | **2.41× faster** |
| Replace a 64 KiB file | 1.51 µs | 2.16 µs · LatticeDB MemoryVfs | **1.43× faster** |
| Replace an 8 MiB file | 684 µs | 757 µs · LatticeDB MemoryVfs | **1.11× faster** |

| Rust SDK | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read 64 B | 949 ns | 236 ns · Wasmer virtual-fs | 4.01× slower |
| Read 64 KiB | 5.88 µs | 3.48 µs · Wasmer virtual-fs | 1.69× slower |
| Read 64 KiB, offset by 1 B | 6.15 µs | 3.45 µs · Wasmer virtual-fs | 1.78× slower |
| Append 64 B | 1.69 µs | 209 ns · Wasmer virtual-fs | 8.07× slower |
| Replace a 64 KiB file | 3.68 µs | 1.78 µs · Wasmer virtual-fs | 2.06× slower |
| Replace an 8 MiB file | 707 µs | 679 µs · Wasmer virtual-fs | 1.04× slower |

[Raw samples](fs.csv) · [Native samples](fs-native.csv) · [Method and rivals](METHOD.md#compare-file-systems-for-javascript-hosts) · [Native method](METHOD.md#measure-private-files)

## Shell

Rivals: bash 5.3 · dash 0.5.12 · psh `234d9a99` natively, and psh and just-bash 3.6.5 on Node.js 26.13.1. 73 scripts, 10 fresh processes each, outputs checked against bash 5.3.

Script time leaves out process start and sandbox creation. Wall time runs from spawn to exit and includes Zembed seeding 1,455 files into memory, while the native shells start in a copy made before the clock starts.

| Against | Script time | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: | ---: |
| bash | 4.37× faster, 73 of 73 | 1.08× faster, 35 of 73 | 1.24× less, 37 of 73 | 3.41× larger, 23 of 73 |
| dash | 2.87× faster, 49 of 49 | 2.18× slower, 11 of 49 | 1.87× more, 14 of 49 | 5.91× larger, 1 of 49 |
| psh | 3.62× faster, 72 of 72 | 1.14× slower, 34 of 72 | 1.09× more, 34 of 72 | 1.70× larger, 23 of 72 |

| Script time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 175 µs | 1.26 ms · dash | **7.19× faster** |
| Start with 1,455 files, run true | 136 µs | 1.28 ms · dash | **9.48× faster** |
| true 100,000 times | 32 ms | 35.3 ms · dash | **1.11× faster** |
| 200,000 arithmetic updates | 233 ms | 461 ms · bash | **1.98× faster** |
| Recursive fib 20 | 72.8 ms | 157 ms · psh | **2.15× faster** |
| $(basename) and $(dirname), 384 files | 9.36 ms | 13 ms · psh | **1.39× faster** |
| grep -rn TODO src | 3.43 ms | 8.2 ms · dash | **2.39× faster** |
| tr a-z A-Z on 1 MiB | 2.09 ms | 4.03 ms · dash | **1.93× faster** |
| jq group_by, 8,000 events | 26.7 ms | 43 ms · psh | **1.61× faster** |
| awk group-by, 20,000 rows | 12.1 ms | 12.2 ms · dash | **1.01× faster** |
| Ten-stage pipeline over a log | 27.6 ms | 28.7 ms · dash | **1.04× faster** |
| git init, add, commit, diff, log | 52 ms | 117 ms · psh | **2.24× faster** |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 1.29 ms | 1.26 ms · dash | 1.03× slower |
| Start with 1,455 files, run true | 19.8 ms | 1.28 ms · dash | 15.42× slower |
| true 100,000 times | 33.6 ms | 35.3 ms · dash | **1.05× faster** |
| 200,000 arithmetic updates | 234 ms | 461 ms · bash | **1.97× faster** |
| Recursive fib 20 | 73.9 ms | 157 ms · psh | **2.12× faster** |
| $(basename) and $(dirname), 384 files | 28.8 ms | 13 ms · psh | 2.21× slower |
| grep -rn TODO src | 23.6 ms | 8.2 ms · dash | 2.88× slower |
| tr a-z A-Z on 1 MiB | 24.1 ms | 4.03 ms · dash | 5.99× slower |
| jq group_by, 8,000 events | 46.3 ms | 43 ms · psh | 1.08× slower |
| awk group-by, 20,000 rows | 32.7 ms | 12.2 ms · dash | 2.68× slower |
| Ten-stage pipeline over a log | 47.6 ms | 28.7 ms · dash | 1.66× slower |
| git init, add, commit, diff, log | 72.3 ms | 117 ms · psh | **1.61× faster** |

**On Node.js.** Zembed and psh run as WebAssembly, just-bash as JavaScript.

| Against | Script time | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: | ---: |
| psh | 1.66× faster, 63 of 69 | 1.26× slower, 15 of 69 | 1.26× more, 15 of 69 | 1.43× larger, 2 of 69 |
| just-bash | 4.48× faster, 57 of 57 | 1.86× faster, 56 of 57 | 1.79× less, 57 of 57 | 1.01× larger, 21 of 57 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 84.9 ms | 66.1 ms · psh | 1.28× slower |
| Start with 1,455 files, run true | 222 ms | 121 ms · psh | 1.84× slower |
| true 100,000 times | 187 ms | 344 ms · psh | **1.84× faster** |
| 200,000 arithmetic updates | 594 ms | 1.06 s · psh | **1.79× faster** |
| Recursive fib 20 | 338 ms | 431 ms · psh | **1.27× faster** |
| $(basename) and $(dirname), 384 files | 311 ms | 164 ms · psh | 1.90× slower |
| grep -rn TODO src | 237 ms | 164 ms · psh | 1.45× slower |
| tr a-z A-Z on 1 MiB | 247 ms | 167 ms · psh | 1.48× slower |
| jq group_by, 8,000 events | 316 ms | 219 ms · psh | 1.44× slower |
| awk group-by, 20,000 rows | 270 ms | 188 ms · psh | 1.44× slower |
| Ten-stage pipeline over a log | 300 ms | 321 ms · psh | **1.07× faster** |

| Sandboxed shell download | Bytes | Gzip bytes |
| :--- | ---: | ---: |
| just-bash `dist/bundle/browser.js` | 1,314,287 | **369,813** |
| Zembed `zembed-core-sh.wasm` and the SDK | 3,047,101 | 1,447,183 |
| psh `psh.wasm` and `js/psh.mjs` | 5,634,076 | 1,948,474 |

[All medians](shells.md) · [Raw samples](shells.csv) · [Method, pins and cases](shells/README.md)

## Python

Rivals: CPython 3.14.7 · PyPy 7.3.23 · RustPython 0.6.0 · MicroPython 1.29.0. 39 workloads, 5 fresh processes each, outputs checked against CPython.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.23× slower, 12 of 38 | 1.21× more, 12 of 38 | 1.24× smaller, 26 of 38 |
| PyPy | 1.41× slower, 11 of 38 | 1.40× more, 11 of 38 | 7.15× smaller, 38 of 38 |
| RustPython | 3.72× faster, 38 of 38 | 3.82× less, 38 of 38 | 5.36× smaller, 38 of 38 |
| MicroPython | 1.76× faster, 21 of 31 | 1.77× less, 21 of 31 | 2.03× smaller, 21 of 31 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and exit | 2.34 ms | 2.48 ms · MicroPython | **1.06× faster** |
| Recursive fib 30 | 178 ms | 68.4 ms · PyPy | 2.61× slower |
| Integer loop | 223 ms | 33.1 ms · PyPy | 6.74× slower |
| n-body floats | 568 ms | 64.2 ms · PyPy | 8.84× slower |
| 400,000 string appends | 108 ms | 2.93 s · RustPython | **27.11× faster** |
| String methods | 449 ms | 217 ms · CPython | 2.07× slower |
| Dict operations | 316 ms | 120 ms · PyPy | 2.63× slower |
| Sort with a key | 153 ms | 197 ms · CPython | **1.29× faster** |
| Generators | 181 ms | 66.2 ms · CPython | 2.73× slower |
| Raise and catch | 170 ms | 64.2 ms · CPython | 2.65× slower |
| Allocate objects | 119 ms | 67.7 ms · PyPy | 1.76× slower |
| 200,000 dicts | fails | 163 ms · PyPy | n/a |

<details><summary>Peak RSS</summary>

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and exit | 6.27 MiB | 3.83 MiB · MicroPython | 1.64× larger |
| Recursive fib 30 | 6.42 MiB | 3.83 MiB · MicroPython | 1.68× larger |
| Integer loop | 6.41 MiB | 3.77 MiB · MicroPython | 1.70× larger |
| n-body floats | 11.4 MiB | 10.7 MiB · CPython | 1.06× larger |
| 400,000 string appends | 10.6 MiB | 11.7 MiB · CPython | **1.11× smaller** |
| String methods | 10.8 MiB | 11.9 MiB · CPython | **1.10× smaller** |
| Dict operations | 17.8 MiB | 16.8 MiB · CPython | 1.06× larger |
| Sort with a key | 33.8 MiB | 33.9 MiB · CPython | **1.00× smaller** |
| Generators | 6.43 MiB | 3.77 MiB · MicroPython | 1.71× larger |
| Raise and catch | 10.8 MiB | 10.2 MiB · CPython | 1.06× larger |
| Allocate objects | 29.7 MiB | 34.4 MiB · MicroPython | **1.16× smaller** |
| 200,000 dicts | fails | 60.8 MiB · MicroPython | n/a |

</details>

| Executable, stripped | Bytes | Standard library on disk |
| :--- | ---: | ---: |
| MicroPython `micropython` | **830,776** | built in, a subset |
| Zembed `bench-python-host`, with JavaScript and the shell | 13,174,792 | built in |
| CPython `python3.14` | 29,219,680 | 26 MB |
| RustPython `rustpython` | 35,523,984 | 17 MB |
| PyPy `libpypy3.11-c.so` | 64,883,440 | 63 MB |

[All medians](python.md) · [Raw samples](python.csv) · [Method and builds](METHOD.md#reproduce-the-python-results) · [Workloads](python/workloads)

## Notes

- **Best rival only.** Each row names the fastest rival whose output matched. The per-rival tables give the geometric mean of Zembed's factor over every workload both ran, then Zembed's wins.
- **Process time.** JavaScript, shell and Python samples run from spawn to exit, so they include process start. CPU is user plus system time of the child.
- **Python heap.** Zembed runs Python at the SDK's ceilings: 10 billion fuel and a 64 MiB heap. `mem_dicts` builds 200,000 dicts and runs out of that heap. MicroPython runs with `-X heapsize=128M` and fails 7 workloads on output or time.
- **Python RSS.** Zembed's Python host also holds the JavaScript engine and the shell, about 6.5 MiB at start against MicroPython's 3.8 MiB.
- **just-bash buffers.** just-bash keeps the caller's buffer on write and returns its stored buffer on read. Its reads and replacements copy nothing, so the file system tables leave them out.
- **Appends.** Node VFS and just-bash copy the whole file on each append, so their 64-byte append slows as the log grows to 2 MiB.
- **File system bridges.** The TypeScript and Rust SDKs reach the private files through the C ABI's byte bridge, and the Zig SDK calls them directly. Each call still encodes its request as JSON, so a 64 B read costs about 1 µs in Rust against Wasmer's 0.24 µs. A TypeScript read copies twice, once inside the core and once out of WebAssembly, where Node VFS copies once.
- **Shell seeding.** Zembed's shell holds every seeded byte in memory, about 25 MiB for the 1,455-file fixture. Native shells read files from disk on demand.
- **Versions.** djs and Ibex build with Rust 1.100.1, QuickJS and MicroPython with GCC 14.2.0, and Zembed with Zig 0.17.1 ReleaseSafe.

### Traces

Memory and CPU over elapsed time, one line per engine, with one idle second before exit. The JavaScript traces come from `780eaa2`, the shell traces from `6dd6518`.

![Resident memory over elapsed time during buffer rotation](charts/pages.png)

![Resident memory over elapsed time during object rotation](charts/batches.png)

[Buffer CPU](charts/pages-cpu.png) · [Object CPU](charts/batches-cpu.png) · Shell memory: [expansion](charts/shells-expansion-rss.png), [jq select](charts/shells-jq-select-rss.png), [sort and uniq](charts/shells-sort-uniq-rss.png), [cat](charts/shells-cat-out-rss.png) · Shell CPU: [expansion](charts/shells-expansion-cpu.png), [jq select](charts/shells-jq-select-cpu.png), [sort and uniq](charts/shells-sort-uniq-cpu.png), [cat](charts/shells-cat-out-cpu.png)

More data from earlier runs: [heap limit sweep](heaps.md), [long sessions](soak.csv), [cell and fleet probes](measurements.txt). [METHOD.md](METHOD.md#uphill-compares-each-workload-separately) explains how CI compares each workload.
