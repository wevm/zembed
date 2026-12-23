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
| Node VFS | 1.04× slower, 3 of 8 |
| memfs | 1.16× slower, 4 of 8 |
| just-bash | 3.64× faster, 2 of 4 |
| tmpfs | 2.98× faster, 6 of 8 |

| TypeScript on WebAssembly | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| Read a 64 KiB file | 19.6 µs | 13.1 µs · Node VFS | 1.49× slower |
| Replace a 64 KiB file | 11.3 µs | 15.1 µs · Node VFS | **1.34× faster** |
| Replace an 8 MiB file | 1.31 ms | 1.4 ms · Node VFS | **1.07× faster** |
| Append a 64 B line to a log | 5.42 µs | 3.23 µs · memfs | 1.68× slower |
| List 16 entries | 7.97 µs | 2.3 µs · Node VFS | 3.47× slower |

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
| Read 64 B | 949 ns | 236 ns | 4.01× slower |
| Read 64 KiB | 5.88 µs | 3.48 µs | 1.69× slower |
| Append 64 B | 1.69 µs | 209 ns | 8.07× slower |
| Replace a 64 KiB file | 3.68 µs | 1.78 µs | 2.06× slower |
| Replace an 8 MiB file | 707 µs | 679 µs | 1.04× slower |

The TypeScript and Rust SDKs reach the files through the C ABI's byte bridge, which encodes each request as JSON, and the Zig SDK calls them directly. just-bash shares the caller's buffers, so the read and replace rows leave it out.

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
| CPython | 1.23× slower, 12 of 38 | 1.21× more, 12 of 38 | 1.24× smaller, 26 of 38 |
| PyPy | 1.41× slower, 11 of 38 | 1.40× more, 11 of 38 | 7.15× smaller, 38 of 38 |
| RustPython | 3.72× faster, 38 of 38 | 3.82× less, 38 of 38 | 5.36× smaller, 38 of 38 |
| MicroPython | 1.76× faster, 21 of 31 | 1.77× less, 21 of 31 | 2.03× smaller, 21 of 31 |

Zembed runs Python at the SDK's 64 MiB heap ceiling, so the workload of 200,000 dicts fails. MicroPython fails seven workloads on output or time.

> **Reproduction**
>
> The [benchmark README](https://github.com/wevm/zembed/blob/main/bench/README.md) holds every table, the binary sizes and the caveats. The [method](https://github.com/wevm/zembed/blob/main/bench/METHOD.md) pins every rival and build, and the raw samples sit beside it.
