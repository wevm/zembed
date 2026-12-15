# Compared to alternatives

Matched benchmarks compare the JavaScript engine with djs, Ibex and QuickJS-NG. Other tables compare the virtual filesystem with in-memory filesystems for each SDK language.

**JavaScript execution and persistence.**

| Capability | [zembed](https://github.com/wevm/zembed/blob/934955c/src/snapshot.zig) | [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) |
| :--- | :---: | :---: | :---: | :---: |
| Durable mid-loop snapshots | ✅ | ❌ | ❌ | ❌ |
| Mid-loop serialization | ✅ | ✅¹ | ❌ | ❌ |
| In-memory preemption | ✅ | ✅ | ✅ | ❌ |
| Fuel budgets | ✅ | ✅ | ✅ | ❌ |
| Realm snapshots | ✅ | ✅ | ✅ | ❌ |
| Object graph serialization | ✅ | ✅ | ✅ | ✅ |

¹ djs can restore a [same-build memory image](https://github.com/earendil-works/djs/blob/21eda41a/crates/djs-core/src/vm/mod.rs) mid-loop. Its durable snapshots require an idle point. zembed resumes mid-loop without recompiling the script on compatible hosts.

**JavaScript performance.** The tables show medians from 16 runs on one Linux x86-64 core. The last column divides the lowest competing median by zembed’s before rounding.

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

The [snapshot benchmark](https://github.com/wevm/zembed/blob/934955c/bench/cell_snap.zig) keeps 20,000 objects live while a cell waits on a call. A fresh process restores the snapshot, settles the call and finishes the run.

| Operation | zembed | djs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Snapshot size | 298415 bytes | 603178 bytes | 2.02× |
| Restore and finish | 4.50 ms | 34.92 ms | 7.75× |

These results use `0a8d8d0` plus the strided byte reduction. The [29-script comparison](https://github.com/wevm/zembed/blob/934955c/bench/README.md) uses `780eaa2` and includes buffer rotation, object rotation and log search.

**Filesystem API in TypeScript.** Zembed checks that a script edits the version it read. The alternatives replace a file whatever its current contents.

Each row uses `path = '/work/price.txt'` and awaits each call. The examples assume `/work` exists.

| Filesystem | Read UTF-8 text | Write by path | List and move |
| :--- | :--- | :--- | :--- |
| [Zembed](https://github.com/wevm/zembed/blob/934955c/bindings/ts/src/Files.ts) `sandbox.fs` | `readText(path)` returns `text` and `file` | `writeText(path, text)` creates, or replaces an observed file at its version | `readdir`, `rename` |
| [AgentOS 0.4.9](https://unpkg.com/@rivet-dev/agentos-core@0.4.9/dist/agent-os.d.ts) `os.filesystem` | Decode the bytes from `readFile(path)` | `writeFile(path, text)` creates or replaces | `readdir`, `move` |
| [just-bash 3.6.4](https://unpkg.com/just-bash@3.6.4/dist/fs/in-memory-fs/in-memory-fs.d.ts) `InMemoryFs` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `mv` |
| [Node 26.13.1 VFS](https://github.com/nodejs/node/blob/v26.13.1/doc/api/vfs.md) `create().promises` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `rename` |
| [memfs 4.80.1](https://unpkg.com/memfs@4.80.1/lib/index.d.ts) `memfs().fs.promises` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `rename` |

Node VFS requires `--experimental-vfs`. Both Node VFS and memfs accept `{ flag: 'wx' }` to refuse an existing path with `EEXIST`. That protects creation, not a later edit.

**Filesystem API in Zig and Rust.**

| Read a range | Zembed | Alternative |
| :--- | :--- | :--- |
| Zig | [`readFile(.{ .path = path, .offset = at, .buffer = buf })`](https://github.com/wevm/zembed/blob/934955c/src/sdk/root.zig) returns a slice of `buf` | [LatticeDB MemoryVfs](https://github.com/wevm/zembed/blob/934955c/bench/storage/lattice.zig) opens a file, reads with `file.read(at, buf)` and closes it. |
| Rust | [`read_file(path, Some((offset, len)))`](https://github.com/wevm/zembed/blob/934955c/bindings/rust/src/sandbox/files.rs) returns a `Vec<u8>` | [Wasmer virtual-fs](https://github.com/wevm/zembed/blob/934955c/bench/storage/files.rs) opens a handle, seeks and reads asynchronously into a buffer. |

**Filesystem performance.** The [benchmarks](https://github.com/wevm/zembed/blob/934955c/bench/README.md#private-filesystem) measure operations by path on a warm in-memory file.
Reads and appends start with an 8 MiB file. Each table shows median times on one Linux x86-64 core.
The last column divides the lowest competing median in each row by zembed’s before rounding.

**Zig.** Zig reuses a caller buffer for reads. Each filesystem ran 36 trials.

| Workload | zembed | LatticeDB MemoryVfs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 78 ns | 200 ns | 2.57× |
| Read 64 KiB | 2.836 µs | 3.390 µs | 1.20× |
| Append 64 B | 80 ns | 409 ns | 5.11× |
| Replace 64 KiB file | 1.440 µs | 2.253 µs | 1.57× |
| Replace 8 MiB file | 553 µs | 956 µs | 1.73× |

**Rust.** Rust returns a new vector for each read. Each filesystem ran 42 trials.

| Workload | zembed | Wasmer `virtual-fs` | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 134 ns | 300 ns | 2.23× |
| Read 64 KiB | 2.858 µs | 2.967 µs | 1.04× |
| Append 64 B | 152 ns | 252 ns | 1.66× |
| Replace 64 KiB file | 1.559 µs | 1.632 µs | 1.05× |
| Replace 8 MiB file | 619 µs | 896 µs | 1.45× |

**TypeScript on WebAssembly.** Node.js and Bun each ran seven trials per filesystem and awaited each file replacement.
N/A means the benchmark has no comparable result for that host.

| Workload | zembed | Node VFS | memfs | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| Replace 64 KiB file on Node.js | 3.04 µs | 14.82 µs | 20.18 µs | 4.88× |
| Replace 8 MiB file on Node.js | 686 µs | 2,816 µs | 4,020 µs | 4.10× |
| Replace 64 KiB file on Bun | 5.43 µs | N/A | 18.46 µs | 3.40× |
| Replace 8 MiB file on Bun | 899 µs | N/A | 1,449 µs | 1.61× |

> **Matched rows only**
>
> Each claim comes from a matched benchmark row run on the same machine. The [benchmark README](https://github.com/wevm/zembed/blob/934955c/bench/README.md) lists the method and raw results.
