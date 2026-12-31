# Zig binding

Follow the [host contract](../../AGENTS.md#host-apis) and the [Zig rules](../../AGENTS.md#zig-rules).

- **Boundary.** `build.zig` translates `include/zembed.h` into the module `c`, and `src/core.zig` maps its statuses, buffers and slices. Never write a signature, code or bound by hand. Import nothing from the repository's `src/`.
- **Header.** `include/zembed.h` is a copy that `zig build abi` writes from the root, since a package reads no file outside its directory.
- **Ownership.** Each native handle has one owner, whose `deinit` releases it. A view of a closed runtime refuses its calls and never reaches the library. The caller passes the allocator and the `std.Io`.
- **Turns.** Calls of one runtime take turns on one lock while its actions, requests and timers run side by side on the caller's `Io`.
- **Tests.** `zig build test -Dlibrary=PATH` runs the suite of `tests/`. `test-abi` drives the C ABI without the package, `fuzz` damages stored machines and checkpoints, and `examples` runs the programs of `examples/`. `-Dlib` and `-Dintl` name the image the library holds, and `-Dsqlite` links the system's SQLite for a library built with it. `-Dfilter=TEXT` selects tests.
- **Programs.** `zig build hosts` installs the hosts that `tests/sdk`, `tests/lib` and `bench/` drive. `bench-files` and `bench-replay` run at `-Doptimize=ReleaseSafe`.
- **Library.** Build one with `blood/tools/host.sh`, which prints its path. `-Dlibraries=DIR` takes `zembedcore-TARGET-IMAGE.a` from a directory, for a build of several targets.

```sh
# From this directory, build the library of the sources and run the suite on it.
library=$(ZEMBED_SQLITE=1 ../../blood/tools/host.sh lib host esnext)
zig build test test-abi fuzz examples -Dsqlite -Dlibrary="$library"
```
