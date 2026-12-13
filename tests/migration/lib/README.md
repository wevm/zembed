# Library conformance

The [runner](../library.mjs) sends the same sources to the native process and a recycled Wasm cell.
It checks both reports against independent expectations, including the absence of extra host calls.
Only Wasm runs the additional connected workspace case.

```sh
# Run all three images offline with Node 24, Zig and wasm-opt.
zig build test-lib
zig build test-lib -Dlib=web
zig build test-lib -Dlib=node
```

`test-hosts` covers the default image. The SDK job runs the other two.
The [pins](../../../oracle.lock) identify the sources below. No test downloads code.

## Web Platform Tests supply 67 synchronous cases

Copy these files by basename from [WPT](https://github.com/web-platform-tests/wpt/tree/c154e12b61df783fb65da501f1b414c4a35db3bb) under [BSD-3-Clause](LICENSE-WPT).
The guest implements only the synchronous assertions these files use. Each file must run its full callback count.

| Source | Cases | Selection |
| --- | ---: | --- |
| `url/urlsearchparams-{delete,getall,set,sort}.any.js` | 29 | All four files unchanged |
| `fetch/api/headers/headers-normalize.any.js` | 3 | Whole file |
| `encoding/textdecoder-fatal.any.js` | 35 | Omit the sole `utf-16le` row. The library supports only UTF-8. |

## Node supplies POSIX vectors and host-independent examples

[Node v24.11.0](https://github.com/nodejs/node/tree/3a6b2fa5cf599ae579eb07f4d2977592b4d64ce0/test/parallel) supplies the following cases under [MIT](LICENSE-Node).
Copy `test-path-normalize.js` from its first `assert.strictEqual(path.posix` through the end into `path-normalize.js`.
The runner checks all 19 comparisons without relying on the guest's `assert` module.

The runner also adapts these `test/parallel` cases to cell output:

- **`test-events-once.js`**: emit after registration and check both listener counts.
- **`test-querystring.js`**: combine duplicate keys and encoded or literal equals signs.
- **`test-string-decoder.js`**: split the four-byte UTF-8 sample at each interior boundary.
- **`test-timers-promises.js`**: compare the promises module with `timers.promises`.
- **`test-util-format.js`**: check five `%d` conversions, including negative zero.

The module matrix adapts [Node's POSIX import case](https://github.com/nodejs/node/blob/3a6b2fa5cf599ae579eb07f4d2977592b4d64ce0/test/es-module/test-esm-path-posix.mjs).
It compares each dynamic import with `require` and checks `path.posix` identity.

Other checks use local contracts and independent vectors. `printf hello | gzip -n` supplies the gzip bytes.
The module matrix checks both spellings of 20 modules, not every export.

## Three compatibility gaps remain

The runner reports exact differences and rejects new failures, changed failures and unexpected passes.
Remove the corresponding expectation when a fix passes the original case.

- **Opaque URLs.** Two delete cases retain a final space instead of `%20`, with and without a fragment.
- **POSIX imports.** Both `path/posix` spellings work through `require` but fail through `import()`.
- **Timer exports.** `timers/promises` exists but `timers.promises` does not.

The [sandbox](../../../specs/032-sandbox/) deliberately restricts network requests, files, the environment and process creation.
The checks require those restrictions independently of upstream compatibility.
Browser contexts, non-UTF-8 codecs, Windows paths and real OS operations fall outside this corpus.
