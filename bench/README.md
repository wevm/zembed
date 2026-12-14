# Benchmarks

[JavaScript](#javascript) · [Shell](#shell) · [Python](#python) · [Commands](#commands) · [Network](#network) · [Filesystem](#filesystem)

Each row compares Linux x86-64 medians. **Zembed vs best** divides the lowest competing median by zembed’s before rounding. Above 1× favors zembed. N/A means no comparable result.

Shell, Python, command and network timings report CPU time. Filesystem timings report elapsed time per operation.

## JavaScript

One core, 16 runs per case at `0a8d8d0` plus the strided byte reduction. The separate [29-script suite](results.md) includes two rotations where Ibex leads.

| Workload | zembed | djs | Ibex | QuickJS | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Cell startup | 0.96 ms | 2.03 ms | 9.83 ms | 1.95 ms | 2.03× |
| Numeric loop | 1.33 ms | 269.22 ms | 79.92 ms | 121.00 ms | 59.87× |
| Function calls | 7.53 ms | 13.35 ms | 14.93 ms | 8.03 ms | 1.07× |
| JSON | 25.97 ms | 50.22 ms | 37.07 ms | 92.24 ms | 1.43× |
| Schema validation | 11.43 ms | 44.69 ms | 17.22 ms | 26.35 ms | 1.51× |
| Generators | 2.29 ms | 43.92 ms | 22.95 ms | 9.71 ms | 4.24× |
| Array pipeline | 10.72 ms | 21.70 ms | 32.28 ms | 16.89 ms | 1.58× |
| Map churn | 19.04 ms | 49.16 ms | 22.59 ms | 19.39 ms | 1.02× |
| 16 MiB buffer | 6.34 ms | 11.10 ms | 15.68 ms | 8.86 ms | 1.40× |
| Empty cell memory | 2.12 MiB | 4.95 MiB | 11.08 MiB | 3.91 MiB | 1.84× |
| Map churn memory | 3.54 MiB | 5.61 MiB | 16.31 MiB | 4.11 MiB | 1.16× |
| 100,000 live objects | 11.43 MiB | 12.71 MiB | 18.33 MiB | 13.77 MiB | 1.11× |

The [snapshot](cell_snap.zig) holds 20,000 live objects. A fresh process restores it and finishes the call.

| Operation | zembed | djs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Snapshot size | 298,415 bytes | 603,178 bytes | 2.02× |
| Restore and finish | 4.50 ms | 34.92 ms | 7.75× |

## Shell

[31 runs per script](shell/programs.md). CPU time includes process startup and external commands.

| Workload | zembed | dash | bash | Nanocode psh | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `echo` | 344 µs | 662 µs | 1,035 µs | 1,872 µs | 1.92× |
| `printf` | 379 µs | 669 µs | 1,085 µs | 2,019 µs | 1.77× |
| Command list | 365 µs | 678 µs | 1,049 µs | 2,030 µs | 1.86× |
| Numeric sort pipeline | 426 µs | 1,597 µs | 2,138 µs | 2,178 µs | 3.75× |
| Write, append and read | 442 µs | 1,334 µs | 1,648 µs | 2,178 µs | 3.02× |
| Executable size | 1,201,744 B | 129,736 B | 1,298,416 B | 13,220,224 B | 0.11× |

## Python

[Seven runs per script](python/programs.md). CPU time includes interpreter startup, which dominates short scripts.

| Workload | zembed | CPython | Nanocode RustPython | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| `print(42)` | 0.223 ms | 11.791 ms | 27.007 ms | 52.87× |
| Loop over 10,000 integers | 0.260 ms | 12.010 ms | 27.826 ms | 46.19× |
| `sum(range(100000))` | 0.341 ms | 12.623 ms | 32.075 ms | 37.02× |
| Sum integers from stdin | 0.304 ms | 11.465 ms | 27.034 ms | 37.71× |
| Parse JSON lines | 0.322 ms | 19.587 ms | 62.640 ms | 60.83× |
| Index 512 dictionary keys | 0.285 ms | 11.526 ms | 26.177 ms | 40.44× |

The [library comparison](pylib/programs.md) covers four cold runs per case. Native led on JSON, but Wasm on Node lost to CPython.

| Workload | zembed | CPython | Nanocode | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| JSON, native | 1.5875 ms | 24.7175 ms | 77.1645 ms | 15.57× |
| JSON, Wasm on Node | 37.001 ms | 24.7175 ms | 77.1645 ms | 0.67× |
| NumPy dot product, native | 1.664 ms | 83.756 ms | 285.289 ms | 50.33× |
| pandas grouping, native | 1.5835 ms | 333.489 ms | 1,050.372 ms | 210.60× |

## Commands

[12 fresh processes per command](utils/results.md). Across 66 shared commands, zembed beat BusyBox on CPU 45 times, lost 20 and tied once.

| Workload | zembed | Host command | BusyBox | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| `cat` | 101.5 µs | 608.5 µs | 102.5 µs | 1.01× |
| `head` | 121.5 µs | 591 µs | 96 µs | 0.79× |
| `grep` | 143 µs | 790 µs | 388.5 µs | 2.72× |
| `sed` | 151 µs | 978.5 µs | 516.5 µs | 3.42× |
| `sort` | 165.5 µs | 697.5 µs | 730.5 µs | 4.21× |
| `sha256sum` | 123.5 µs | 1,457 µs | 169 µs | 1.37× |
| `wc` | 125.5 µs | 905 µs | 111 µs | 0.88× |

### Pipelines

[30 runs of two `cat` stages](jobs/pairs.md). Zembed runs a fixed plan. The shells also parse the command.

| Workload | zembed | dash + GNU cat | BusyBox | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| Copy 1 B | 231 µs | 1,868.5 µs | 434.5 µs | 1.88× |
| Copy 4 KiB | 240.5 µs | 1,859 µs | 418.5 µs | 1.74× |
| Copy 64 KiB | 281 µs | 1,946.5 µs | 454 µs | 1.62× |
| Peak memory, 64 KiB | 844 KiB | 1,848 KiB | 708 KiB | 0.84× |

### Durable jobs

[12 runs per fleet](recovery/pairs.md). Both hosts save the pipeline to SQLite and resume after restart. CPU time excludes startup.

| Workload | zembed native | Node.js + SQLite | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Save 1 machine | 2.102 ms | 2.828 ms | 1.35× |
| Resume 1 machine | 6.548 ms | 8.041 ms | 1.23× |
| Resume 10 machines | 46.990 ms | 57.472 ms | 1.22× |
| Resume 50 machines | 187.375 ms | 145.965 ms | 0.78× |

## Network

[24 cold runs over loopback HTTP](network/native.md). Only the Zig SDK writes a SQLite journal. Native commands finished sooner on every request despite two CPU wins for zembed.

| Workload | zembed | curl | Wget | Git | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `curl` GET 32 KiB | 4.209 ms | 5.843 ms | 2.473 ms | N/A | 0.59× |
| `wget` GET 32 KiB | 4.172 ms | 5.843 ms | 2.473 ms | N/A | 0.59× |
| `curl` POST | 4.908 ms | 5.920 ms | N/A | N/A | 1.21× |
| List Git heads | 3.634 ms | N/A | N/A | 8.348 ms | 2.30× |

## Filesystem

[Warm path operations](measurements.md#private-filesystem) exclude disk I/O and startup. Reads and appends start with an 8 MiB file.

### Zig

Zig reuses a caller buffer for reads. Each filesystem ran 36 trials.

| Workload | zembed | LatticeDB MemoryVfs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 78 ns | 200 ns | 2.57× |
| Read 64 KiB | 2.836 µs | 3.390 µs | 1.20× |
| Append 64 B | 80 ns | 409 ns | 5.11× |
| Replace 64 KiB file | 1.440 µs | 2.253 µs | 1.57× |
| Replace 8 MiB file | 553 µs | 956 µs | 1.73× |

### Rust

Rust returns a new vector for each read. Each filesystem ran 42 trials.

| Workload | zembed | Wasmer `virtual-fs` | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 134 ns | 300 ns | 2.23× |
| Read 64 KiB | 2.858 µs | 2.967 µs | 1.04× |
| Append 64 B | 152 ns | 252 ns | 1.66× |
| Replace 64 KiB file | 1.559 µs | 1.632 µs | 1.05× |
| Replace 8 MiB file | 619 µs | 896 µs | 1.45× |

### TypeScript (Wasm)

Node.js and Bun each ran seven trials per filesystem and awaited each file replacement.

| Workload | zembed | Node VFS | memfs | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| Replace 64 KiB file on Node.js | 3.04 µs | 14.82 µs | 20.18 µs | 4.88× |
| Replace 8 MiB file on Node.js | 686 µs | 2,816 µs | 4,020 µs | 4.10× |
| Replace 64 KiB file on Bun | 5.43 µs | N/A | 18.46 µs | 3.40× |
| Replace 8 MiB file on Bun | 899 µs | N/A | 1,449 µs | 1.61× |

[Detailed measurements](measurements.md) · [Reproduction](METHOD.md) · [Mixed workloads](os/README.md)
