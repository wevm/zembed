# Benchmarks

Zembed against the fastest rival on each workload, one section per tool. Every result counted only after its output matched the reference.

**How to read the tables.** "Against" rows give the geometric mean of Zembed's factor over every workload both ran, then Zembed's wins. Workload rows name the fastest rival as 100%. One Linux x86-64 machine, an Intel Xeon at 2.60 GHz pinned to one core, ran every section.

**JavaScript.** djs `21eda41a`, QuickJS `1febd3c` and Ibex `97a44c3` ran 29 scripts, 12 fresh processes each. Times run from spawn to exit.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| djs | 4.07× faster, 29 of 29 | 4.88× less, 29 of 29 | 1.86× smaller, 29 of 29 |
| Ibex | 3.89× faster, 29 of 29 | 4.70× less, 29 of 29 | 3.85× smaller, 29 of 29 |
| QuickJS | 3.03× faster, 28 of 29 | 3.62× less, 28 of 29 | 1.50× smaller, 28 of 29 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 1.16 ms | 1.7 ms · QuickJS | **1.46× faster** |
| 40,000 JSON rows | 29.8 ms | 43.5 ms · Ibex | **1.46× faster** |
| 50,000 promise waits | 9.81 ms | 20.7 ms · djs | **2.11× faster** |
| Fill a Map and sort its objects | 212 ms | 349 ms · QuickJS | **1.64× faster** |
| Restore a snapshot and finish | 4.69 ms | 38.7 ms · djs | **8.25× faster** |
| Rotate 160 batches of 5,000 objects | 119 ms | 121 ms · Ibex | **1.02× faster** |

**File system.** Each rival is an in-memory file system a Node.js harness can hold in its own process: Node 26.15.1's VFS, memfs 4.80.1 and just-bash 3.6.5's `InMemoryFs`. tmpfs through `node:fs` is the kernel's, with no sandbox. Each call awaits a promise and owns its result.

| Against | Operation time |
| :--- | ---: |
| Node VFS | 2.33× faster, 5 of 8 |
| memfs | 2.14× faster, 8 of 8 |
| just-bash | 11.07× faster, 4 of 4 |
| tmpfs | 7.18× faster, 8 of 8 |

| TypeScript on WebAssembly | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read a 64 KiB file | 14.3 µs | 12.1 µs · Node VFS | 1.18× slower |
| Read an 8 MiB file | 1.47 ms | 1.49 ms · Node VFS | **1.01× faster** |
| Replace a 64 KiB file | 3.71 µs | 13.6 µs · Node VFS | **3.66× faster** |
| Replace an 8 MiB file | 749 µs | 1.69 ms · Node VFS | **2.26× faster** |
| Append a 64 B line to a log | 2.65 µs | 3.1 µs · memfs | **1.17× faster** |
| stat a file | 1.27 µs | 1.54 µs · just-bash | **1.21× faster** |
| List 16 entries | 2.8 µs | 2.06 µs · Node VFS | 1.36× slower |
| Seed 1,457 files | 67 ms | 50.7 ms · Node VFS | 1.32× slower |

**Native file systems.** Zig reuses a caller buffer for reads, and Rust returns a new vector. Each SDK faces the library beside it in its language, over nine trials.

| Zig SDK | Zembed | LatticeDB MemoryVfs (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read 64 B | 134 ns | 151 ns | **1.12× faster** |
| Read 64 KiB | 3.33 µs | 3.68 µs | **1.11× faster** |
| Append 64 B | 114 ns | 275 ns | **2.41× faster** |
| Replace a 64 KiB file | 1.51 µs | 2.16 µs | **1.43× faster** |
| Replace an 8 MiB file | 684 µs | 757 µs | **1.11× faster** |

| Rust SDK | Zembed | Wasmer virtual-fs (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read 64 B | 152 ns | 260 ns | **1.71× faster** |
| Read 64 KiB | 3.83 µs | 3.71 µs | 1.03× slower |
| Append 64 B | 183 ns | 213 ns | **1.16× faster** |
| Replace a 64 KiB file | 1.9 µs | 1.94 µs | **1.03× faster** |
| Replace an 8 MiB file | 718 µs | 698 µs | 1.03× slower |

All three SDKs read, write, stat and list through binary calls with no JSON, and TypeScript seeds its files the same way. The Rust rows Zembed trails sit within the spread of nine trials. just-bash shares the caller's buffers, so the read and replace rows leave it out.

**Shell.** bash 5.3.9, dash 0.5.12 and psh `234d9a99` ran natively, and psh and just-bash 3.6.5 on Node.js 26.15.1. 73 scripts, 10 fresh processes each, matched bash 5.3's output.

| Against | Script time | Wall time | Peak RSS |
| :--- | ---: | ---: | ---: |
| bash, native | 4.16× faster, 73 of 73 | 2.86× faster, 72 of 73 | 1.16× larger, 43 of 73 |
| dash, native | 2.86× faster, 49 of 49 | 1.81× faster, 46 of 49 | 1.33× larger, 8 of 49 |
| psh, native | 3.48× faster, 72 of 72 | 2.38× faster, 71 of 72 | 1.78× smaller, 63 of 72 |
| psh, Node.js | 1.42× faster, 58 of 69 | 1.43× faster, 60 of 69 | 1.16× smaller, 66 of 69 |
| just-bash, Node.js | 4.24× faster, 57 of 57 | 3.20× faster, 57 of 57 | 1.54× smaller, 57 of 57 |

Script time leaves out process start and sandbox creation. Each sandbox reads the 1,455-file fixture from disk when a script opens a file, as the native shells do: Zembed through a read-only backend and just-bash through its `OverlayFs`.

**Python.** CPython 3.14.7, PyPy 7.3.23, RustPython 0.6.0 and MicroPython 1.29.0 ran 39 workloads, 5 fresh processes each, matched against CPython's output.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.21× slower, 12 of 39 | 1.19× more, 12 of 39 | 1.22× smaller, 26 of 39 |
| PyPy | 1.42× slower, 11 of 39 | 1.40× more, 11 of 39 | 6.92× smaller, 39 of 39 |
| RustPython | 3.65× faster, 39 of 39 | 3.75× less, 39 of 39 | 5.26× smaller, 39 of 39 |
| MicroPython | 1.70× faster, 21 of 32 | 1.70× less, 21 of 32 | 1.96× smaller, 21 of 32 |

Zembed runs every workload, including 200,000 dicts, within the SDK's 64 MiB heap ceiling. MicroPython fails seven workloads on output or time.

> **Reproduction**
>
> The [benchmark README](https://github.com/wevm/zembed/blob/main/bench/README.md) holds every table, the binary sizes and the caveats. The [method](https://github.com/wevm/zembed/blob/main/bench/METHOD.md) pins every rival and build, and the raw samples sit beside it.
