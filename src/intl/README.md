# Native Intl

`src/intl` resolves and formats Intl.getCanonicalLocales, Intl.Locale, Intl.NumberFormat, Intl.PluralRules, Intl.Collator with String.prototype.localeCompare, and Intl.DateTimeFormat for the Intl image. `src/lib/intl/native.js` reads each constructor's options in ECMA-402 order and calls `intl.zig` through the `%Intl%` native. The design follows djs's `builtins/intl.ts` and `crates/djs-core/src/builtins/intl` at nanocode `3696f9d0` (MIT or Apache-2.0, Copyright Earendil Inc, [`LICENSE-djs`](LICENSE-djs)).

The module is pure. It reads no clock, opens no file and allocates nothing. Every buffer has a fixed size, and the reply goes to a buffer the engine supplies.

## Data

`data/*.zint` hold the tables: one file of number and date data and collation tailorings per locale, `locale.zint` for the locale-wide tables, plural rules included, `collation.zint` for the root collation order, and `zones.zint` for the time zone and calendar tables every locale shares. A cell reads them in place, with no copy and no decode. `data.Source` takes a locale's bytes as a borrowed slice. `tags.zig` lists every locale with a file.

**Native builds embed every file, and Wasm modules embed English alone.** `data.Embedded(true)` holds the 59 locale files and `locale.zint` (7,952,918 bytes) in read-only data. `data.Embedded(false)` holds `en`, the five `en-*` files and `locale.zint` (872,358 bytes). Every build embeds `collation.zint` (300,492 bytes) and `zones.zint` (247,732 bytes) once, beside them, and only the Intl modules link any of them. A bare native cell, `zembed-cell` and the image builder format over every embedded file.

**A sandbox serves English and the files its host supplies.** `data.Set` reads a supplied file first and an embedded English file second, on every target, so native and Wasm sandboxes format alike. A host supplies each file under the tag its header names, as `javascript({ locales: { de } })` in TypeScript. `data.check` rejects a damaged header or directory, another kind, a body whose SHA-256 differs from the header's, and another tag.

**A native sandbox can name every embedded file.** `data.Builtin` lists the 59 locale files as supplied files, which the SDKs offer as `locales.builtin`. A build with the formatter borrows each file in place, and one without holds each 96-byte header, which binds snapshots alike. Wasm modules lack the files, so they lack the list.

**The list skips `data.check`.** A comptime pass checks each header's magic, version, kind and tag, and `zig build tidy` checks each body against its header's SHA-256. A snapshot then binds each tag and sum as supplying the file by hand does.

**A missing locale falls back to English.** Negotiation reads the set, so `supportedLocalesOf('de-DE')` returns an empty list without a `de` file. `resolvedOptions().locale` then reads `en-US`, as ECMA-402's ResolveLocale returns the default locale.

**A snapshot binds the set.** It ends with each supplied tag and SHA-256. A restore under other, missing or extra files refuses with `StaleSnapshot`, and its message names the first cause: `locale de-DE differs`, `locale de-DE missing` or `locale fr extra`.

**A supplied file costs its size once per sandbox.** The sandbox copies each file into its memory at creation, and every cell reads that copy. The 53 non-English files take 578 to 377,776 bytes, 133,595 on average, and `de.zint` takes 237,076. Han collation orders and date tables make `zh.zint` the largest.

| Offset | Field |
| --- | --- |
| 0 | magic `ZINT` |
| 4 | u16 format version, 1 |
| 6 | u16 kind: 0 locale tables, 1 one locale, 2 shared zones and calendars, 3 root collation |
| 8 | ICU version and 16 CLDR version, 8 bytes each |
| 24 | the tag, 16 bytes, zero padded |
| 40 | SHA-256 of every byte from 96 on |
| 72 | u32 string count, u32 offset of the string ends, u32 offset of the pool |
| 84 | u32 table count, u32 offset of the directory, u32 reserved |
| 96 | the directory: u16 id, u16 columns, u32 cells and u32 offset per table |

Each cell is a u16, a string id or a small number as its table defines. String 0 is empty. The string ends are u32 offsets into the UTF-8 pool. Row tables of a locale fall back to its parent row by row, and the parent chain ends at English.

**Date tables take ids 20 to 53 in a locale file.** Ids below 20 hold numbers, and ids 80 to 86 collation. `datedata.zig` names each date table and column: names, pattern keys and rows, styles, zone names, calendars (40, 41) and ranges (50 to 53). `en.zint` adds English's own pattern tables (28 to 32). `zones.zint` holds the zone list, aliases, offset history and name tuples since 1800 (60 to 68), and the Chinese, Korean and Hijri years (70 to 73). The format version stays 1, since a reader of version 1 ignores tables it does not know.

**A locale's dates come from the first file of its parent chain with date tables,** and English formats the rest. DateTimeFormat supports the languages of djs's list that have a file. Amharic has none, so it formats as English.

## Collation

`collate.zig` reads the root order of `collation.zint`, and `collator.zig` resolves options and compares. Both port djs's `collate.rs` and `ducet.rs`. A comparison streams collation elements from both strings at once and stops at the first difference, so it holds no sort key. The root tables come from CLDR's `FractionalUCA_SHORT.txt`, the data ICU builds its root collator from.

**A locale file carries its tailorings.** Tables 80 to 86 of a locale file hold its collation row (flags, script reorder, tailoring and Han order ids), its tailored letters, its Han orders and its Korean syllable keys. A host that supplies `de.zint` supplies German collation with it. A language without table 80 falls back to English, the root order.

**The collator departs from Node in a few places.** It serves djs's 31 languages, so `hi`, `fa`, `sr` and others resolve to `en-US`. It offers no `searchjl` or Swedish `trad` collation.

**Every locale offers ICU's root `emoji` and `eor` types.** They resolve as ICU resolves them, and sort as the locale's standard order, since their CLDR root.xml rules are not ported.

**Some orders differ from ICU 78.** The Japanese prolonged sound mark sorts by the root order, Catalan search does not contract `l·l`, and `fr-CA` does not sort accents backward. A lone surrogate sorts as U+FFFD. A run of over 128 combining marks loses canonical order, and a numeric run caps at 254 digits. `tests/intl/departures.txt` lists the parity cases each one fails.

## Generators

The number and locale generators read Node's ICU, so the tables follow the Node that runs them. The recorded files come from Node v26.15.1 with ICU 78.3 and CLDR 48.0, whose JSON release `locales.mjs` also reads.

`dates.mjs` re-encodes djs's generated Rust tables, which djs's scripts/intl-dtf, intl-cal and intl-tz probed from Node v22 with ICU 78.3. V8 now writes a space where those tables hold U+202F, and `dtf.zig` maps it at output.

```sh
# Number data for each locale, the locale tables from the CLDR JSON in DIR, then the date
# tables from a djs checkout in DJS, which reopens each locale file numbers.mjs wrote.
node src/intl/gen/numbers.mjs
node src/intl/gen/locales.mjs DIR
# The root collation order from CLDR 48's common/uca/FractionalUCA_SHORT.txt.
node src/intl/gen/collation.mjs FractionalUCA_SHORT.txt
# The date tables, after the number and collation tables they keep.
node src/intl/gen/dates.mjs DJS
```

`numbers.mjs` writes each locale's collation tables through `collation.mjs`.
