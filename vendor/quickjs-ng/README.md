# quickjs-ng

The oracle of `jsdiff`, `jsfuzz`, `jsmod`, and `cell-metrics` (`src/cell/qjs.zig`), copied unchanged from quickjs-ng/quickjs at `a71d444be5f72cb6b3418aff4f05cffb8af3690f` (2026-11-16), the revision `oracle.lock` pins. License: MIT, in `LICENSE`.

Only the engine's sources are copied: `quickjs.c`, `libregexp.c`, `libunicode.c`, `dtoa.c`, and the headers they include. `quickjs-libc.c`, `qjs.c`, `qjsc.c`, the tests, and the build files are left out, since cells reach the host only through `src/cell/prelude.js`.

```sh
# Copy the same files again at a new pin
git -C quickjs checkout <rev>
cp quickjs/{LICENSE,quickjs.c,quickjs.h,quickjs-atom.h,quickjs-opcode.h,quickjs-c-atomics.h,libregexp.c,libregexp.h,libregexp-opcode.h,libunicode.c,libunicode.h,libunicode-table.h,dtoa.c,dtoa.h,cutils.h,list.h,builtin-*.h} vendor/quickjs-ng/
```

`build.zig` (`qjsModule`) compiles them with `-D_GNU_SOURCE` and with warnings off, against the libc Zig ships for each target. Only `qjs-cell` and `jsmod` link them, never the `zembed` or `cell` modules or `zembed-cell`.
