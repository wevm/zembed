# Intl and Temporal images

`zig build -Dintl=true` records `runtime.js`, `collator.js`, `native.js` and `warm.js` in that
order, and `javascript({ lib: ['esnext.intl'] })` selects the result. `native.js` replaces the
polyfill's `Intl.NumberFormat`, `Intl.PluralRules`, `Intl.Locale`, `Intl.getCanonicalLocales` and
the `toLocaleString` methods of numbers with the engine's formatter in [`src/intl`](../../intl).
`warm.js` parses the English date patterns once, so each cell starts with them.
The [FormatJS](https://github.com/formatjs/formatjs) versions and integrity hashes live in `package-lock.json`.
The generator expands date patterns, time zones and collation pages on first use in the cell.
`casing.mjs` uses the Unicode 17.0.0
[combining classes](https://www.unicode.org/Public/17.0.0/ucd/extracted/DerivedCombiningClass.txt)
under the [Unicode license](../idna/LICENSE-Unicode).

## Locales

Numbers and plural rules format in every locale `src/intl` has a table for. Dates, lists and
relative times format English only. The collator holds the root order and the tailorings of every
locale except Japanese, Korean and Chinese. Other locales format as English, the default locale.

`locales/<tag>.js` adds one locale to an image: plural rules, numbers, dates, relative time and
lists. Run it as a setup script after the Intl scripts, as the
[Intl guide](../../../site/src/content/intl.md) shows.

The directory holds ar, ar-EG, de, de-AT, en-GB, en-IN, es, fa, fr, hi, it, ja, ko, pl, pt,
pt-PT, ru, sl, sv, th, tr, zh and zh-Hant. `ja.js`, `ko.js` and `zh.js` also add their
collation, and `zh.js` adds the Chinese calendar names.

To ship another locale, add its tag to `extra` in `build.mjs` and run both generators.

```sh
# The calendar plugin and DateTimeFormat specify different peer patch levels.
cd src/lib/intl
npm ci --legacy-peer-deps
node build.mjs
node collator.mjs
```

Run the full Test262 corpus from the repository root. Scripts run in both modes unless the test specifies one.

```sh
# Use the Test262 revision in oracle.lock.
zig build test262 -Dtest262=vendor/test262 -Dtest262-all \
  -Dimage-script=src/lib/intl/runtime.js -Dimage-script=src/lib/intl/collator.js
```
