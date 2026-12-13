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

## Web Platform Tests supply 161 callbacks and 4,036 URL vectors

Copy these files by basename from [WPT](https://github.com/web-platform-tests/wpt/tree/c154e12b61df783fb65da501f1b414c4a35db3bb) under [BSD-3-Clause](LICENSE-WPT).
The guest runs synchronous tests and awaits each promise test. Each file must finish its full callback count.

| Source | Cases | Selection |
| --- | ---: | --- |
| `url/urlsearchparams-{delete,getall,set,sort}.any.js` | 29 | All four files unchanged |
| `fetch/api/headers/headers-normalize.any.js` | 3 | Whole file |
| `encoding/textdecoder-fatal.any.js` | 35 | Omit the sole `utf-16le` row. The library supports only UTF-8. |
| `encoding/api-surrogates-utf8.any.js` | 6 | Whole file |
| `FileAPI/blob/Blob-{array-buffer,bytes,text}.any.js` | 26 | Whole files |
| `xhr/formdata/{delete,foreach,get,has,iteration,set}.any.js` | 26 | Whole files under `formdata/` |
| `fetch/api/response/response-{init-contenttype,static-error,static-json}.any.js` | 36 | Whole files |
| `url/resources/urltestdata{,-javascript-only}.json` | 990 | Constructor with the supplied base |
| `url/resources/setters_tests.json` | 284 | All setter rows |
| `url/resources/toascii.json` | 87 | URL constructor branch of `toascii.window.js` |
| `url/resources/IdnaTestV2.json` | 2,675 | `IdnaTestV2.any.js` skips the empty input. [Unicode license](url/LICENSE-Unicode) |

Copy the JSON files unchanged into `url/`. The [adapter](urls.mjs) omits comments and checks each specified property or constructor rejection.
One vector counts once across properties, images and hosts.

## Node supplies POSIX vectors and host-independent examples

[Node v24.11.0](https://github.com/nodejs/node/tree/3a6b2fa5cf599ae579eb07f4d2977592b4d64ce0/test/parallel) supplies the following cases under [MIT](LICENSE-Node).
Copy `test-path-normalize.js` from its first `assert.strictEqual(path.posix` through the end into `path-normalize.js`.
The runner checks 200 comparisons without relying on the guest's `assert` module.

| Source | Comparisons | Selection without the `test-` prefix |
| --- | ---: | --- |
| `test-path-normalize.js` | 19 | POSIX assertions above |
| `test-path-extname.js` | 42 | Lines 9 to 53 without `__filename`, POSIX only |
| `test-buffer-compare.js` | 17 | Line 6 to the last comparison before `assert.throws` |
| `test-buffer-indexof.js` | 65 | Lines 5 to 82 |
| `test-buffer-isencoding.js` | 24 | Line 6 to the end |
| `test-crypto-hmac.js` | 33 | Lines 72 to 113 and 121 to 265. Omit unsupported SHA-224 at execution. |

The runner also adapts these `test/parallel` cases to cell output:

- **`test-crypto-hmac.js`**: split the SHA-1 input across two updates.
- **`test-events-once.js`**: emit after registration and check both listener counts.
- **`test-querystring-multichar-separator.js`**: parse and serialize both separator pairs.
- **`test-querystring.js`**: combine duplicate keys and encoded or literal equals signs.
- **`test-string-decoder.js`**: split the four-byte UTF-8 sample at each interior boundary.
- **`test-timers-promises.js`**: compare the promises module with `timers.promises`.
- **`test-util-format.js`**: check five `%d` conversions, including negative zero.

The module matrix adapts [Node's POSIX import case](https://github.com/nodejs/node/blob/3a6b2fa5cf599ae579eb07f4d2977592b4d64ce0/test/es-module/test-esm-path-posix.mjs).
It compares each dynamic import with `require` and checks `path.posix` identity.

Other checks use local contracts and independent vectors. `printf hello | gzip -n` supplies the gzip bytes.
The module matrix checks both spellings of 20 modules, not every export.

## Generated inputs check all 65,536 byte pairs

The [matrix](matrices.mjs) compares whole and split UTF-8 decoding against the host Node runtime. Use Node 24.11.0 to match the pin.
The Node image also checks `isAscii`, `isUtf8`, `readUInt16BE`, `readInt16LE` and `writeUInt16LE` on those same inputs.
These inputs do not count as upstream cases.

## The gate detects both regressions and unexpected passes

Of 4,197 WPT cases, 3,018 pass. The [URL departures](url/departures.json) record 1,174 failures by zero-based vector index after filtering and first differing field.
`accepted` and `rejected` mark constructor differences. IDNA accounts for 1,139 failures in `IdnaTestV2` alone.

Three FormData tests expect live iteration. Two Response tests cannot construct multipart bodies in the unbound cells.
The runner checks the exact callback titles and errors. Remove each departure when its case passes on both hosts.

```sh
# Fail on any departure after the full run.
ZEMBED_WPT_STRICT=1 zig build test-lib -Dlib=web
```

Opaque paths encode only the last space before a query or fragment.
Both `path/posix` spellings resolve through `require` and `import()`.
The `timers.promises` getter and named export share the `timers/promises` module.

The [sandbox](../../../specs/032-sandbox/) deliberately restricts network requests, files, the environment and process creation.
The checks require those restrictions independently of upstream compatibility.
Browser contexts, non-UTF-8 codecs, Windows paths and real OS operations fall outside this corpus.
