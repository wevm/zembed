# Compared to alternatives

These tables compare Zembed's JavaScript engine and filesystem with alternatives. [Benchmarks](#benchmarks) compares their speed.

**JavaScript execution and persistence.**

| Capability | [zembed](https://github.com/wevm/zembed/blob/934955c/src/snapshot.zig) | [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) |
| :--- | :---: | :---: | :---: | :---: |
| Durable mid-loop snapshots | ✅ | ❌ | ❌ | ❌ |
| Mid-loop serialization | ✅ | ✅¹ | ❌ | ❌ |
| In-memory preemption | ✅ | ✅ | ✅ | ❌ |
| Fuel budgets | ✅ | ✅ | ✅ | ❌ |
| Realm snapshots | ✅ | ✅ | ✅ | ❌ |
| Object graph serialization | ✅ | ✅ | ✅ | ✅ |

¹ djs restores a [same-build memory image](https://github.com/earendil-works/djs/blob/21eda41a/crates/djs-core/src/vm/mod.rs) mid-loop. Its durable snapshots require an idle point.

**Filesystem API in TypeScript.** Zembed checks that a script edits the version it read. The alternatives replace a file whatever its contents.

| Filesystem | Read UTF-8 text | Write by path | List and move |
| :--- | :--- | :--- | :--- |
| [Zembed](https://github.com/wevm/zembed/blob/934955c/bindings/ts/src/Files.ts) `sandbox.fs` | `readText(path)` returns `text` and `file` | `writeText(path, text)` creates, or replaces an observed file at its version | `readdir`, `rename` |
| [AgentOS 0.4.9](https://unpkg.com/@rivet-dev/agentos-core@0.4.9/dist/agent-os.d.ts) `os.filesystem` | Decode the bytes from `readFile(path)` | `writeFile(path, text)` creates or replaces | `readdir`, `move` |
| [just-bash 3.6.4](https://unpkg.com/just-bash@3.6.4/dist/fs/in-memory-fs/in-memory-fs.d.ts) `InMemoryFs` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `mv` |
| [Node 26.13.1 VFS](https://github.com/nodejs/node/blob/v26.13.1/doc/api/vfs.md) `create().promises` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `rename` |
| [memfs 4.80.1](https://unpkg.com/memfs@4.80.1/lib/index.d.ts) `memfs().fs.promises` | `readFile(path, 'utf8')` | `writeFile(path, text)` creates or replaces | `readdir`, `rename` |

Node VFS and memfs accept `{ flag: 'wx' }`, which protects creation but not a later edit.

**Filesystem API in Zig and Rust.**

| Read a range | Zembed | Alternative |
| :--- | :--- | :--- |
| Zig | [`readFile(.{ .path = path, .offset = at, .buffer = buf })`](https://github.com/wevm/zembed/blob/934955c/src/sdk/root.zig) returns a slice of `buf` | [LatticeDB MemoryVfs](https://github.com/wevm/zembed/blob/934955c/bench/storage/lattice.zig) opens a file, reads with `file.read(at, buf)` and closes it. |
| Rust | [`read_file(path, Some((offset, len)))`](https://github.com/wevm/zembed/blob/934955c/bindings/rust/src/sandbox/files.rs) returns a `Vec<u8>` | [Wasmer virtual-fs](https://github.com/wevm/zembed/blob/934955c/bench/storage/files.rs) opens a handle, seeks and reads asynchronously into a buffer. |

> **Matched rows only**
>
> Each speed claim comes from a matched benchmark row on one machine. The [benchmark README](https://github.com/wevm/zembed/blob/934955c/bench/README.md#private-filesystem) lists the method, the filesystem timings and raw results.
