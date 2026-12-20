# Native Intl

`src/intl` resolves and formats Intl.getCanonicalLocales, Intl.Locale, Intl.NumberFormat and Intl.PluralRules for the Intl image. `src/lib/intl/native.js` reads each constructor's options in ECMA-402 order and calls `intl.zig` through the `%Intl%` native. The design follows djs's `builtins/intl.ts` and `crates/djs-core/src/builtins/intl` at nanocode `3696f9d0` (MIT or Apache-2.0, Copyright Earendil Inc, [`LICENSE-djs`](LICENSE-djs)).

The module is pure. It reads no clock, opens no file and allocates nothing. Every buffer has a fixed size, and the reply goes to a buffer the engine supplies.

## Data

`data/*.zint` hold the tables: one file of number data per locale, and `locale.zint` for the locale-wide tables, plural rules included. A cell reads them in place, with no copy and no decode. `data.Source` takes a locale's bytes as a borrowed slice. `tags.zig` lists every locale with a file.

**Native builds embed every file, and Wasm modules embed English alone.** `data.Embedded(true)` holds all 60 files (1,118,596 bytes) in read-only data. `data.Embedded(false)` holds `en`, the five `en-*` files and `locale.zint` (208,246 bytes). A bare native cell, `zembed-cell` and the image builder format over every embedded file.

**A sandbox serves English and the files its host supplies.** `data.Set` reads a supplied file first and an embedded English file second, on every target, so native and Wasm sandboxes format alike. A host supplies each file under the tag its header names, as `javascript({ locales: { de } })` in TypeScript. `data.check` rejects a damaged header or directory, another kind, a body whose SHA-256 differs from the header's, and another tag.

**A native sandbox can name every embedded file.** `data.Builtin` lists the 59 locale files as supplied files, which the SDKs offer as `locales.builtin`. A build with the formatter borrows each file in place, and one without holds each 96-byte header, which binds snapshots alike. Wasm modules lack the files, so they lack the list.

**The list skips `data.check`.** A comptime pass checks each header's magic, version, kind and tag, and `zig build tidy` checks each body against its header's SHA-256. A snapshot then binds each tag and sum as supplying the file by hand does.

**A missing locale falls back to English.** Negotiation reads the set, so `supportedLocalesOf('de-DE')` returns an empty list without a `de` file. `resolvedOptions().locale` then reads `en-US`, as ECMA-402's ResolveLocale returns the default locale.

**A snapshot binds the set.** It ends with each supplied tag and SHA-256. A restore under other, missing or extra files refuses with `StaleSnapshot`, and its message names the first cause: `locale de-DE differs`, `locale de-DE missing` or `locale fr extra`.

**A supplied file costs its size once per sandbox.** The sandbox copies each file into its memory at creation, and every cell reads that copy. The 53 non-English files take 554 to 44,762 bytes, 17,176 on average, and `de.zint` takes 19,196.

| Offset | Field |
| --- | --- |
| 0 | magic `ZINT` |
| 4 | u16 format version, 1 |
| 6 | u16 kind: 0 locale tables, 1 one locale |
| 8 | ICU version and 16 CLDR version, 8 bytes each |
| 24 | the tag, 16 bytes, zero padded |
| 40 | SHA-256 of every byte from 96 on |
| 72 | u32 string count, u32 offset of the string ends, u32 offset of the pool |
| 84 | u32 table count, u32 offset of the directory, u32 reserved |
| 96 | the directory: u16 id, u16 columns, u32 cells and u32 offset per table |

Each cell is a u16, a string id or a small number as its table defines. String 0 is empty. The string ends are u32 offsets into the UTF-8 pool. Row tables of a locale fall back to its parent row by row, and the parent chain ends at English.

## Generators

Both generators read Node's ICU, so the tables follow the Node that runs them. The recorded files come from Node v26.15.1 with ICU 78.3 and CLDR 48.0, whose JSON release `locales.mjs` also reads.

```sh
# Number data for each locale, then the locale tables from the CLDR JSON in DIR.
node src/intl/gen/numbers.mjs
node src/intl/gen/locales.mjs DIR
```
