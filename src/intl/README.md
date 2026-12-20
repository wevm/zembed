# Native Intl

`src/intl` resolves and formats Intl.getCanonicalLocales, Intl.Locale, Intl.NumberFormat and Intl.PluralRules for the Intl image. `src/lib/intl/native.js` reads each constructor's options in ECMA-402 order and calls `intl.zig` through the `%Intl%` native. The design follows djs's `builtins/intl.ts` and `crates/djs-core/src/builtins/intl` at nanocode `3696f9d0` (MIT or Apache-2.0, Copyright Earendil Inc, [`LICENSE-djs`](LICENSE-djs)).

The module is pure. It reads no clock, opens no file and allocates nothing. Every buffer has a fixed size, and the reply goes to a buffer the engine supplies.

## Data

`data/*.zint` hold the tables: one file of number data per locale, and `locale.zint` for the locale-wide tables, plural rules included. A cell reads them in place from read-only data, with no copy and no decode. `data.Source` takes a locale's bytes as a borrowed slice, so a Wasm host can supply them. Every cell of an Intl image embeds every file for now, and a Wasm host can later supply all but English and `locale.zint`.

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
