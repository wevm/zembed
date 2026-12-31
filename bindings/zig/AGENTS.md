# Zig binding

Follow the [host contract](../../AGENTS.md#host-apis). The Zig rules below hold for this binding and for the small Zig tools in `tools/`.

- **Boundary.** `build.zig` translates `include/zembed.h` into the module `c`, and `src/core.zig` maps its statuses, buffers and slices. Never write a signature, code or bound by hand. Import nothing from the repository's `src/`.
- **Header.** `include/zembed.h` is a copy that `repo abi` writes from the root, since a consumer reads only the files of the package.
- **Package.** The `build.zig` and `build.zig.zon` at the repository's root are what `zig fetch` takes, and add the module `sdk` through this `build.zig`. List every file a consumer's build reads in `.paths` there. `repo run test:package:zig` runs a consumer on the packed package.
- **Dependencies.** None. The commit of a release alone pins its own C libraries in the root `build.zig.zon`, each a lazy dependency that `tools/zigpins.zig` writes, so a build fetches the one it links.
- **Ownership.** Each native handle has one owner, whose `deinit` releases it. A view of a closed runtime refuses its calls and never reaches the library. The caller passes the allocator and the `std.Io`.
- **Turns.** Calls of one runtime take turns on one lock while its actions, requests and timers run side by side on the caller's `Io`.
- **Tests.** `zig build test -Dlibrary=PATH` runs the suite of `tests/`. `test-abi` drives the C ABI without the package, `fuzz` damages stored machines and checkpoints, and `examples` runs the programs of `examples/`. `-Dlib` and `-Dintl` name the image the library holds, and `-Dsqlite` links the system's SQLite for a library built with it. `-Dfilter=TEXT` selects tests.
- **Programs.** `zig build hosts` installs the hosts that `tests/sdk`, `tests/lib` and `bench/` drive. `bench-files` and `bench-replay` run at `-Doptimize=ReleaseSafe`.
- **Library.** Build one with `tools/host.sh`, which prints its path. `-Dlibraries=DIR` takes `zembedcore-TARGET-IMAGE.a` from a directory, for a build of several targets.

```sh
# From this directory, build the library of the sources and run the suite on it.
library=$(ZEMBED_SQLITE=1 ../../tools/host.sh lib host esnext)
zig build test test-abi fuzz examples -Dsqlite -Dlibrary="$library"
```

## Zig rules

These rules come from TigerBeetle's [TIGER_STYLE.md](https://github.com/tigerbeetle/tigerbeetle/blob/a2a3c7064519e08233abe26c54a43fca2f9ad9bc/docs/TIGER_STYLE.md) (**TS**), Ghostty at `5ebe501a` (**GH**) and the [0.15](https://ziglang.org/download/0.15.1/release-notes.html), [0.16](https://ziglang.org/download/0.16.0/release-notes.html) and [0.17](https://ziglang.org/download/0.17.0/release-notes.html) release notes (**RN15** to **RN17**). Explain a departure in the commit body.

### Version

- **Pin 0.17.1.** `tools/ci/install.sh` installs it. Zig does not enforce `minimum_zig_version`, so a wrong compiler fails late.
- **`repo run tidy` rejects the removed and deprecated APIs it can match by text** (`src/apps/repo/tidy.blood`). Add an entry when a new one bites.
- **No `usingnamespace`, `async` or `await`.** Concurrency lives in `std.Io` (RN15).
- **Use the concrete `std.Io.Reader` and `Writer` with a caller's buffer, and flush** (RN15). `GenericReader`, `AnyReader` and `FixedBufferStream` are gone. Use `.fixed(buf)` (RN16).
- **`std.ArrayList` is unmanaged.** Initialize with `.empty` and pass the allocator per call (RN15).
- **All I/O takes an `Io`,** including clock and entropy, and `main(init: std.process.Init)` supplies it (RN16). `std.time.Timer` became `std.Io.Timestamp`.
- **Removed in 0.17:** `a ** b` (use `@splat`), `errdefer |err|`, `void{}`, `i0` and `@cImport` (use translate-c).
- **Deprecated in 0.17:** `@intFromEnum` and `@enumFromInt` become `@backingInt` and `@fromBackingInt`, `std.fmt.allocPrint` becomes `gpa.print`, and `DebugAllocator` becomes `SafeAllocator`.
- **Three 0.17 changes compile but change behavior.** `@hasDecl` sees only `pub` declarations, `containsAtLeastScalar` swapped its last two parameters, and `@bitCast` on arrays and vectors was redefined.

### Code

- **Every API that allocates takes an `Allocator`, and the package never picks one.** Document ownership and lifetime on every returned pointer or slice. Put `defer` and `errdefer` directly after the acquisition (TS).
- **Bound everything.** Loops have a stated maximum, queues have a cap, and a reached bound is a typed error (TS).
- **Reserve first, then mutate infallibly**, so a failure leaves state unchanged.
- **Assert programmer errors, return operating errors.** Never assert on bytes from outside the process, and never exit from the package. Split compound asserts (TS).
- **Use named error sets at public boundaries, never `anyerror`.** A vtable or callback may hold one, marked `// tidy: vtable` on the same line. Propagate out of memory.
- **Propagate `error.Canceled`.** Only the requester may swallow it. Any other code calls `io.recancel()` (RN16).
- **Validate enums from C in every build mode** (GH `src/terminal/c/AGENTS.md`).
- **Naming.** `camelCase` functions, `snake_case` variables, fields, and files, `PascalCase` types. Mark a declaration `pub` only when another file uses it.
- **Every module starts with a `//!` comment** that states its responsibility. Comments state invariants and reasons, not mechanics.

### Learned facts

- **`zig build` caches its configuration without the environment.** A changed variable has no effect until the command line changes, so pass options as `-D` flags.
- **ReleaseSafe fills undefined buffers, and every `alloc`, `dupe` and `free`.** Zig 0.17.1 wrote 4 KiB of `0xaa` for each scratch array on a hot path.
- **std zeroes a 256 KiB thread-local signal stack in every thread**, unless the root sets `std.options.signal_stack_size` to null.
- **`@min` with a comptime bound narrows its result type.** Give the result an explicit width before shifting it.
- **`zig build --fuzz` exits 0 when a fuzz test fails, and searches only the first fuzz test of a binary.** Check the output for `failed with error`, and build one binary per test.
- **Use `Smith.bytes` for a corpus of bytes.** `Smith.value(u8)` reads eight corpus bytes, so a three-byte seed missed a damaged authentication tag.
- **`zig fetch` of an archive with a root directory can cache it under a hash that a later build refuses.** Pack a library at the top of its archive, as `tools/zigpins.zig` states.
- **Each type that `std.json` parses or writes is its own code.** Share one parser across types.
