# Zembed benchmarks

Each row compares Zembed with the fastest rival on that workload. The rival is 100%, and the last column gives Zembed's factor. A result counts only when its output matched the reference before timing.

[JavaScript](#javascript) · [File system](#file-system) · [Shell](#shell) · [Python](#python) · [Notes](#notes)

One Linux 6.1 x86-64 machine ran every section: an Intel Xeon at 2.60 GHz with four virtual CPUs, pinned with `taskset`, on 23 December 2026 at Zembed [`e75ca42`](https://github.com/wevm/zembed/commit/e75ca422ca210c3142257baaadc0e485abf5715e), and the JavaScript section later that day. The shell section ran on the same machine type on 17 December at [`6dd6518`](https://github.com/wevm/zembed/commit/6dd6518c).

## JavaScript

Rivals: djs `21eda41a` · QuickJS `1febd3c` · Ibex `97a44c3`. 29 scripts, 12 fresh processes each, outputs checked, at Zembed [`0675d63`](https://github.com/wevm/zembed/commit/0675d635). The host ran slower than for the other sections, so compare ratios rather than times across sections.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| djs | 4.07× faster, 29 of 29 | 4.88× less, 29 of 29 | 1.86× smaller, 29 of 29 |
| Ibex | 3.89× faster, 29 of 29 | 4.70× less, 29 of 29 | 3.85× smaller, 29 of 29 |
| QuickJS | 3.03× faster, 28 of 29 | 3.62× less, 28 of 29 | 1.50× smaller, 28 of 29 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 1.16 ms | 1.7 ms · QuickJS | **1.46× faster** |
| 3 million loop iterations | 1.5 ms | 77.1 ms · Ibex | **51.28× faster** |
| Function calls | 9.11 ms | 10.7 ms · QuickJS | **1.17× faster** |
| 40,000 JSON rows | 29.8 ms | 43.5 ms · Ibex | **1.46× faster** |
| Match and replace | 13.4 ms | 12.9 ms · QuickJS | 1.04× slower |
| Join, split and search strings | 21.9 ms | 22.8 ms · QuickJS | **1.04× faster** |
| Fill a Map and sort its objects | 212 ms | 349 ms · QuickJS | **1.64× faster** |
| 50,000 promise waits | 9.81 ms | 20.7 ms · djs | **2.11× faster** |
| Search a log line 1,000 times | 7.63 ms | 35.8 ms · djs | **4.69× faster** |
| Keep 100,000 objects live | 12.3 ms | 23.6 ms · Ibex | **1.91× faster** |
| Touch one 16 MiB buffer | 8.61 ms | 10.9 ms · QuickJS | **1.27× faster** |
| Rotate 160 batches of 5,000 objects | 119 ms | 121 ms · Ibex | **1.02× faster** |
| Cycle through 64 buffers | 45 ms | 72.3 ms · Ibex | **1.61× faster** |

<details><summary>CPU time and peak RSS</summary>

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 622 µs | 1.52 ms · QuickJS | **2.44× less** |
| 3 million loop iterations | 803 µs | 76.1 ms · Ibex | **94.76× less** |
| Function calls | 8.35 ms | 10.4 ms · QuickJS | **1.25× less** |
| 40,000 JSON rows | 29 ms | 43.1 ms · Ibex | **1.49× less** |
| Match and replace | 12.7 ms | 12.7 ms · QuickJS | 1.00× more |
| Join, split and search strings | 21.3 ms | 22.6 ms · QuickJS | **1.06× less** |
| Fill a Map and sort its objects | 211 ms | 348 ms · QuickJS | **1.65× less** |
| 50,000 promise waits | 9.19 ms | 20.4 ms · djs | **2.23× less** |
| Search a log line 1,000 times | 6.99 ms | 35.5 ms · djs | **5.08× less** |
| Keep 100,000 objects live | 11.6 ms | 23.2 ms · Ibex | **2.00× less** |
| Touch one 16 MiB buffer | 7.91 ms | 10.6 ms · QuickJS | **1.35× less** |
| Rotate 160 batches of 5,000 objects | 118 ms | 121 ms · Ibex | **1.03× less** |
| Cycle through 64 buffers | 44.3 ms | 71.5 ms · Ibex | **1.61× less** |

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 2.07 MiB | 3.89 MiB · QuickJS | **1.87× smaller** |
| 3 million loop iterations | 2.09 MiB | 3.93 MiB · QuickJS | **1.88× smaller** |
| Function calls | 2.08 MiB | 3.92 MiB · QuickJS | **1.89× smaller** |
| 40,000 JSON rows | 4.95 MiB | 5.27 MiB · QuickJS | **1.06× smaller** |
| Match and replace | 4.8 MiB | 5.41 MiB · QuickJS | **1.13× smaller** |
| Join, split and search strings | 7.05 MiB | 8.02 MiB · QuickJS | **1.14× smaller** |
| Fill a Map and sort its objects | 21.9 MiB | 24.8 MiB · QuickJS | **1.13× smaller** |
| 50,000 promise waits | 3.11 MiB | 3.96 MiB · QuickJS | **1.27× smaller** |
| Search a log line 1,000 times | 2.34 MiB | 4.03 MiB · QuickJS | **1.72× smaller** |
| Keep 100,000 objects live | 9.9 MiB | 12.7 MiB · djs | **1.28× smaller** |
| Touch one 16 MiB buffer | 18.2 MiB | 19.7 MiB · QuickJS | **1.08× smaller** |
| Rotate 160 batches of 5,000 objects | 9.02 MiB | 7.37 MiB · QuickJS | 1.22× larger |
| Cycle through 64 buffers | 20.5 MiB | 21.9 MiB · QuickJS | **1.07× smaller** |

</details>

| Snapshot with 20,000 live objects | Zembed | djs (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start, build and write | 13.1 ms | 26.2 ms | **2.00× faster** |
| Snapshot size | 109,699 B | 603,178 B | **5.50× smaller** |
| Restore and finish in a fresh process | 4.69 ms | 38.7 ms | **8.25× faster** |

| Stripped executable | Bytes |
| :--- | ---: |
| Zembed `zembed-cell` | **2,452,792** |
| QuickJS `qjs` | 2,887,960 |
| djs | 4,184,760 |
| Ibex | 11,897,736 |

[All medians](results.md) · [Raw samples](samples.csv) · [Method and builds](METHOD.md) · [Memory and CPU traces](#traces)

## File system

Rivals for JavaScript hosts: Node VFS (Node.js 26.15.1) · memfs 4.80.1 · just-bash 3.6.5 `InMemoryFs` · tmpfs through `node:fs`. Each is an in-memory file system a Node.js harness can hold in its own process, and tmpfs is the kernel's, with no sandboxing. 7 fresh processes per backend, every read checked by SHA-256.

| Against | Operation time |
| :--- | ---: |
| Node VFS | 2.33× faster, 5 of 8 |
| memfs | 2.14× faster, 8 of 8 |
| just-bash | 11.07× faster, 4 of 4 |
| tmpfs | 7.18× faster, 8 of 8 |

| Operation | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read a 64 KiB file | 14.3 µs | 12.1 µs · Node VFS | 1.18× slower |
| Read an 8 MiB file | 1.47 ms | 1.49 ms · Node VFS | **1.01× faster** |
| Replace a 64 KiB file | 3.71 µs | 13.6 µs · Node VFS | **3.66× faster** |
| Replace an 8 MiB file | 749 µs | 1.69 ms · Node VFS | **2.26× faster** |
| Append a 64 B line to a log | 2.65 µs | 3.1 µs · memfs | **1.17× faster** |
| stat a file | 1.27 µs | 1.54 µs · just-bash | **1.21× faster** |
| List 16 entries | 2.8 µs | 2.06 µs · Node VFS | 1.36× slower |
| Seed 1,457 files | 67 ms | 50.7 ms · Node VFS | 1.32× slower |

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Whole run, all operations | 326 MiB | 167 MiB · tmpfs | 1.96× larger |

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Whole run, all operations | 2.20 s | 3.46 s · memfs | **1.58× less** |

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
| Read 64 B | 152 ns | 260 ns · Wasmer virtual-fs | **1.71× faster** |
| Read 64 KiB | 3.83 µs | 3.71 µs · Wasmer virtual-fs | 1.03× slower |
| Read 64 KiB, offset by 1 B | 3.92 µs | 3.84 µs · Wasmer virtual-fs | 1.02× slower |
| Append 64 B | 183 ns | 213 ns · Wasmer virtual-fs | **1.16× faster** |
| Replace a 64 KiB file | 1.9 µs | 1.94 µs · Wasmer virtual-fs | **1.03× faster** |
| Replace an 8 MiB file | 718 µs | 698 µs · Wasmer virtual-fs | 1.03× slower |

[Raw samples](fs.csv) · [Native samples](fs-native.csv) · [Method and rivals](METHOD.md#compare-file-systems-for-javascript-hosts) · [Native method](METHOD.md#measure-private-files)

## Shell

Rivals: bash 5.3.9 · dash 0.5.12 · psh `234d9a99` natively, and psh and just-bash 3.6.5 on Node.js 26.15.1. 73 scripts, 10 fresh processes each, outputs checked against bash 5.3.

Script time leaves out process start and runtime creation. Wall time runs from spawn to exit. Each sandboxed shell reads the 1,455-file fixture from disk when a script opens a file, as the native shells do, and keeps the script's edits in memory. Zembed mounts a read-only backend, and just-bash its `OverlayFs`.

Every shell's `cp-mv-rm` samples come from a later run of that script alone, after the overlay stopped asking the backend below directories it made.

| Against | Script time | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: | ---: |
| bash | 4.17× faster, 73 of 73 | 2.87× faster, 72 of 73 | 3.43× less, 72 of 73 | 1.16× larger, 43 of 73 |
| dash | 2.87× faster, 49 of 49 | 1.82× faster, 46 of 49 | 2.26× less, 48 of 49 | 1.34× larger, 8 of 49 |
| psh | 3.49× faster, 72 of 72 | 2.39× faster, 71 of 72 | 2.58× less, 72 of 72 | 1.79× smaller, 63 of 72 |

| Script time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 156 µs | 1.11 ms · dash | **7.08× faster** |
| Start with 1,455 files, run true | 144 µs | 1.16 ms · dash | **8.09× faster** |
| true 100,000 times | 38.8 ms | 40.2 ms · dash | **1.03× faster** |
| 200,000 arithmetic updates | 281 ms | 539 ms · bash | **1.92× faster** |
| Recursive fib 20 | 91.6 ms | 172 ms · psh | **1.88× faster** |
| $(basename) and $(dirname), 384 files | 10.9 ms | 15.2 ms · psh | **1.39× faster** |
| grep -rn TODO src | 5.25 ms | 8.11 ms · dash | **1.54× faster** |
| tr a-z A-Z on 1 MiB | 1.79 ms | 3.62 ms · dash | **2.03× faster** |
| jq group_by, 8,000 events | 27.4 ms | 43.1 ms · psh | **1.57× faster** |
| awk group-by, 20,000 rows | 12.4 ms | 13.8 ms · bash | **1.11× faster** |
| Ten-stage pipeline over a log | 28.9 ms | 31.3 ms · dash | **1.08× faster** |
| git init, add, commit, diff, log | 78.4 ms | 133 ms · dash | **1.70× faster** |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 919 µs | 1.11 ms · dash | **1.21× faster** |
| Start with 1,455 files, run true | 981 µs | 1.16 ms · dash | **1.18× faster** |
| true 100,000 times | 40 ms | 40.2 ms · dash | **1.01× faster** |
| 200,000 arithmetic updates | 282 ms | 539 ms · bash | **1.91× faster** |
| Recursive fib 20 | 92.5 ms | 172 ms · psh | **1.86× faster** |
| $(basename) and $(dirname), 384 files | 11.8 ms | 15.2 ms · psh | **1.29× faster** |
| grep -rn TODO src | 6.16 ms | 8.11 ms · dash | **1.32× faster** |
| tr a-z A-Z on 1 MiB | 4.12 ms | 3.62 ms · dash | 1.14× slower |
| jq group_by, 8,000 events | 28.4 ms | 43.1 ms · psh | **1.52× faster** |
| awk group-by, 20,000 rows | 13.5 ms | 13.8 ms · bash | **1.02× faster** |
| Ten-stage pipeline over a log | 30 ms | 31.3 ms · dash | **1.04× faster** |
| git init, add, commit, diff, log | 79.7 ms | 133 ms · dash | **1.67× faster** |

**On Node.js.** Zembed and psh run as WebAssembly, just-bash as JavaScript.

| Against | Script time | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: | ---: |
| psh | 1.43× faster, 58 of 69 | 1.44× faster, 61 of 69 | 1.49× less, 61 of 69 | 1.16× smaller, 66 of 69 |
| just-bash | 4.28× faster, 57 of 57 | 3.22× faster, 57 of 57 | 3.12× less, 57 of 57 | 1.54× smaller, 57 of 57 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and run true | 73.3 ms | 68 ms · psh | 1.08× slower |
| Start with 1,455 files, run true | 80.5 ms | 121 ms · psh | **1.50× faster** |
| true 100,000 times | 186 ms | 348 ms · psh | **1.87× faster** |
| 200,000 arithmetic updates | 678 ms | 1.12 s · psh | **1.66× faster** |
| Recursive fib 20 | 326 ms | 465 ms · psh | **1.43× faster** |
| $(basename) and $(dirname), 384 files | 177 ms | 174 ms · psh | 1.02× slower |
| grep -rn TODO src | 123 ms | 168 ms · psh | **1.37× faster** |
| tr a-z A-Z on 1 MiB | 109 ms | 175 ms · psh | **1.60× faster** |
| jq group_by, 8,000 events | 144 ms | 226 ms · psh | **1.57× faster** |
| awk group-by, 20,000 rows | 118 ms | 193 ms · psh | **1.65× faster** |
| Ten-stage pipeline over a log | 181 ms | 340 ms · psh | **1.88× faster** |

| Sandboxed shell download | Bytes | Gzip bytes |
| :--- | ---: | ---: |
| just-bash `dist/bundle/browser.js` | 1,314,287 | **369,813** |
| Zembed `zembed-core-sh.wasm` and the SDK | 3,226,417 | 1,524,279 |
| psh `psh.wasm` and `js/psh.mjs` | 5,634,076 | 1,948,474 |

[All medians](shells.md) · [Raw samples](shells.csv) · [Method, pins and cases](shells/README.md)

## Python

Rivals: CPython 3.14.7 · PyPy 7.3.23 · RustPython 0.6.0 · MicroPython 1.29.0. 39 workloads, 5 fresh processes each, outputs checked against CPython.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.21× slower, 12 of 39 | 1.19× more, 12 of 39 | 1.22× smaller, 26 of 39 |
| PyPy | 1.42× slower, 11 of 39 | 1.40× more, 11 of 39 | 6.92× smaller, 39 of 39 |
| RustPython | 3.65× faster, 39 of 39 | 3.75× less, 39 of 39 | 5.26× smaller, 39 of 39 |
| MicroPython | 1.70× faster, 21 of 32 | 1.70× less, 21 of 32 | 1.96× smaller, 21 of 32 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and exit | 2.3 ms | 2.4 ms · MicroPython | **1.04× faster** |
| Recursive fib 30 | 180 ms | 79.7 ms · CPython | 2.26× slower |
| Integer loop | 223 ms | 34.8 ms · PyPy | 6.41× slower |
| n-body floats | 623 ms | 68.1 ms · PyPy | 9.16× slower |
| 400,000 string appends | 106 ms | 2.93 s · RustPython | **27.57× faster** |
| String methods | 482 ms | 180 ms · CPython | 2.68× slower |
| Dict operations | 333 ms | 121 ms · PyPy | 2.76× slower |
| Sort with a key | 153 ms | 215 ms · CPython | **1.41× faster** |
| Generators | 164 ms | 65 ms · CPython | 2.52× slower |
| Raise and catch | 150 ms | 59 ms · CPython | 2.54× slower |
| Allocate objects | 137 ms | 68.5 ms · PyPy | 2.00× slower |
| 200,000 dicts | 337 ms | 153 ms · PyPy | 2.20× slower |

<details><summary>Peak RSS</summary>

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and exit | 6.35 MiB | 3.87 MiB · MicroPython | 1.64× larger |
| Recursive fib 30 | 6.5 MiB | 3.84 MiB · MicroPython | 1.69× larger |
| Integer loop | 6.49 MiB | 3.78 MiB · MicroPython | 1.72× larger |
| n-body floats | 11.4 MiB | 10.7 MiB · CPython | 1.06× larger |
| 400,000 string appends | 10.8 MiB | 11.8 MiB · CPython | **1.09× smaller** |
| String methods | 10.9 MiB | 12 MiB · CPython | **1.10× smaller** |
| Dict operations | 18 MiB | 16.8 MiB · CPython | 1.07× larger |
| Sort with a key | 33.7 MiB | 33.9 MiB · CPython | **1.00× smaller** |
| Generators | 6.51 MiB | 3.83 MiB · MicroPython | 1.70× larger |
| Raise and catch | 10.9 MiB | 10.2 MiB · CPython | 1.07× larger |
| Allocate objects | 29.8 MiB | 34.3 MiB · MicroPython | **1.15× smaller** |
| 200,000 dicts | 64.8 MiB | 60.7 MiB · MicroPython | 1.07× larger |

</details>

| Executable, stripped | Bytes | Standard library on disk |
| :--- | ---: | ---: |
| MicroPython `micropython` | **830,776** | built in, a subset |
| Zembed `bench-python-host`, with JavaScript and the shell | 13,192,328 | built in |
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
- **File system bridges.** All three SDKs read, write, stat and list through binary C ABI calls, and a TypeScript read copies each byte once, out of the volume's pages. A TypeScript write without a store copies straight into the pages. The rows Zembed still loses are a fresh allocation per 64 KiB read, a cold module at seeding, and read results that wait for collection in RSS.
- **Shell fixture.** Zembed's shell reads the 1,455-file fixture through a read-only backend, so a script pays only for the files it opens. The volume caches what it reads, so a script that reads a 3 MiB file holds it whole, where dash streams 4 KiB at a time.
- **Versions.** djs and Ibex build with Rust 1.100.1, QuickJS and MicroPython with GCC 14.2.0, and Zembed with Zig 0.17.1 ReleaseSafe.

### Traces

Memory and CPU over elapsed time, one line per engine, with one idle second before exit. The JavaScript traces come from `780eaa2`, the shell traces from `4488d89`.

![Resident memory over elapsed time during buffer rotation](charts/pages.png)

![Resident memory over elapsed time during object rotation](charts/batches.png)

[Buffer CPU](charts/pages-cpu.png) · [Object CPU](charts/batches-cpu.png) · Shell memory: [expansion](charts/shells-expansion-rss.png), [jq select](charts/shells-jq-select-rss.png), [sort and uniq](charts/shells-sort-uniq-rss.png), [cat](charts/shells-cat-out-rss.png) · Shell CPU: [expansion](charts/shells-expansion-cpu.png), [jq select](charts/shells-jq-select-cpu.png), [sort and uniq](charts/shells-sort-uniq-cpu.png), [cat](charts/shells-cat-out-cpu.png)

More data from earlier runs: [heap limit sweep](heaps.md), [long sessions](soak.csv), [cell and fleet probes](measurements.txt). [METHOD.md](METHOD.md#uphill-compares-each-workload-separately) explains how CI compares each workload.
