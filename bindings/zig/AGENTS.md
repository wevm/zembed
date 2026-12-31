# Zig binding

Follow the [host contract](../../AGENTS.md#host-apis) and the [Zig rules](../../AGENTS.md#zig-rules).

- **Boundary.** `build.zig` translates `include/zembed.h` into the module `c`, and `src/core.zig` maps its statuses, buffers and slices. Never write a signature, code or bound by hand. Import nothing from the repository's `src/`.
- **Header.** `include/zembed.h` is a copy that `zig build abi` writes from the root, since a package reads no file outside its directory.
- **Ownership.** Each native handle has one owner, whose `deinit` releases it. A view of a closed runtime refuses its calls and never reaches the library. The caller passes the allocator and the `std.Io`.
- **Turns.** Calls of one runtime take turns on one lock while its actions, requests and timers run side by side on the caller's `Io`.
- **Tests.** `zig build test -Dlibrary=PATH` runs the suite of `tests/`, and `zig build examples -Dlibrary=PATH` the programs of `examples/`. `-Dlib` and `-Dintl` name the image the library holds, and `-Dsqlite` links the system's SQLite for a library built with it. `-Dfilter=TEXT` selects tests. `-Dlibraries=DIR` takes `zembedcore-TARGET-IMAGE.a` from a directory, for a build of several targets.

```sh
# From the root, build a library, then run the suite and the examples on it.
zig build core -Doptimize=safe -Dsqlite=true --prefix /tmp/zembed-core
(cd bindings/zig && zig build test examples -Dlibrary=/tmp/zembed-core/lib/libzembedcore.a -Dsqlite)
```
