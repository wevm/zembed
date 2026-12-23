# Benchmarks

Zembed against the fastest rival on each workload, one section per tool. Every result counted only after its output matched the reference.

**How to read the tables.** "Against" rows give the geometric mean of Zembed's factor over every workload both ran, then Zembed's wins. Workload rows name the fastest rival as 100%. One Linux x86-64 machine, an Intel Xeon at 2.60 GHz pinned to one core, ran every section.

**JavaScript.** djs `21eda41a`, QuickJS `1febd3c` and Ibex `97a44c3` ran 29 scripts, 12 fresh processes each. Times run from spawn to exit.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| djs | 3.57× faster, 29 of 29 | 4.25× less, 29 of 29 | 1.81× smaller, 28 of 29 |
| Ibex | 3.65× faster, 28 of 29 | 4.40× less, 28 of 29 | 3.74× smaller, 29 of 29 |
| QuickJS | 2.69× faster, 28 of 29 | 3.21× less, 28 of 29 | 1.45× smaller, 28 of 29 |

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Start and print 1 | 837 µs | 1.24 ms · QuickJS | **1.49× faster** |
| 40,000 JSON rows | 24.8 ms | 32.4 ms · Ibex | **1.30× faster** |
| 50,000 promise waits | 8.31 ms | 15 ms · djs | **1.81× faster** |
| Fill a Map and sort its objects | 172 ms | 263 ms · QuickJS | **1.53× faster** |
| Restore a snapshot and finish | 4.33 ms | 32.9 ms · djs | **7.59× faster** |
| Rotate 160 batches of 5,000 objects | 183 ms | 93.9 ms · Ibex | 1.95× slower |

**File system.** Each rival is an in-memory file system a Node.js harness can hold in its own process: Node 26.15.1's VFS, memfs 4.80.1 and just-bash 3.6.5's `InMemoryFs`. tmpfs through `node:fs` is the kernel's, with no sandbox. Each call awaits a promise and owns its result.

| Against | Operation time |
| :--- | ---: |
| Node VFS | 1.42× slower, 1 of 8 |
| memfs | 1.55× slower, 0 of 8 |
| just-bash | 3.42× faster, 2 of 4 |
| tmpfs | 2.27× faster, 5 of 8 |

| TypeScript on WebAssembly | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read a 64 KiB file | 23.7 µs | 12.1 µs · Node VFS | 1.96× slower |
| Replace a 64 KiB file | 23.9 µs | 11.4 µs · Node VFS | 2.09× slower |
| Replace an 8 MiB file | 3.6 ms | 1.8 ms · Node VFS | 2.00× slower |
| Append a 64 B line to a log | 6.39 µs | 3.24 µs · memfs | 1.97× slower |
| List 16 entries | 8.7 µs | 2.25 µs · Node VFS | 3.86× slower |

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
| Read 64 B | 1.94 µs | 260 ns | 7.47× slower |
| Read 64 KiB | 57.2 µs | 3.78 µs | 15.11× slower |
| Append 64 B | 2 µs | 213 ns | 9.40× slower |
| Replace a 64 KiB file | 4.15 µs | 1.91 µs | 2.17× slower |
| Replace an 8 MiB file | 761 µs | 709 µs | 1.07× slower |

The TypeScript and Rust SDKs reach the files through the C ABI's byte bridge, and the Zig SDK calls them directly. just-bash shares the caller's buffers, so the read and replace rows leave it out.

**Shell.** bash 5.3, dash 0.5.12 and psh `234d9a99` ran natively, and psh and just-bash 3.6.5 on Node.js. 73 scripts, 10 fresh processes each, matched bash 5.3's output.

| Against | Script time | Wall time | Peak RSS |
| :--- | ---: | ---: | ---: |
| bash, native | 4.37× faster, 73 of 73 | 1.08× faster, 35 of 73 | 3.41× larger, 23 of 73 |
| dash, native | 2.87× faster, 49 of 49 | 2.18× slower, 11 of 49 | 5.91× larger, 1 of 49 |
| psh, native | 3.62× faster, 72 of 72 | 1.14× slower, 34 of 72 | 1.70× larger, 23 of 72 |
| psh, Node.js | 1.66× faster, 63 of 69 | 1.26× slower, 15 of 69 | 1.43× larger, 2 of 69 |
| just-bash, Node.js | 4.48× faster, 57 of 57 | 1.86× faster, 56 of 57 | 1.01× larger, 21 of 57 |

Script time leaves out process start and sandbox creation. Wall time includes Zembed seeding 1,455 files into memory, while the native shells start in a copy made before the clock starts.

**Python.** CPython 3.14.7, PyPy 7.3.23, RustPython 0.6.0 and MicroPython 1.29.0 ran 39 workloads, 5 fresh processes each, matched against CPython's output.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.44× slower, 9 of 38 | 1.43× more, 9 of 38 | 1.20× smaller, 23 of 38 |
| PyPy | 1.71× slower, 9 of 38 | 1.70× more, 9 of 38 | 6.92× smaller, 38 of 38 |
| RustPython | 3.05× faster, 38 of 38 | 3.12× less, 38 of 38 | 5.18× smaller, 38 of 38 |
| MicroPython | 1.48× faster, 16 of 31 | 1.47× less, 16 of 31 | 1.95× smaller, 21 of 31 |

Zembed runs Python at the SDK's 64 MiB heap ceiling, so the workload of 200,000 dicts fails. MicroPython fails seven workloads on output or time.

> **Reproduction**
>
> The [benchmark README](https://github.com/wevm/zembed/blob/main/bench/README.md) holds every table, the binary sizes and the caveats. The [method](https://github.com/wevm/zembed/blob/main/bench/METHOD.md) pins every rival and build, and the raw samples sit beside it.
