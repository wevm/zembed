# Intl and Temporal images

`tools/images.sh realm esnext-intl` records `runtime.js`, `native.js` and `warm.js` in that order, and
`javascript({ lib: ['esnext.intl'] })` selects the result. `native.js` replaces the polyfill's
`Intl.NumberFormat`, `Intl.PluralRules`, `Intl.Locale`, `Intl.getCanonicalLocales`,
`Intl.DateTimeFormat` and the `toLocaleString` methods of numbers and dates, and adds
`Intl.Collator` and `String.prototype.localeCompare`, with the engine's formatter in
[`src/intl`](../../intl). DateTimeFormat formats Temporal values, and Temporal's
`toLocaleString` methods format through it, so both agree in every locale.
`warm.js` formats one English date while recording. Since `native.js` replaces DateTimeFormat, it
no longer warms the polyfill's patterns.
The [FormatJS](https://github.com/formatjs/formatjs) versions and integrity hashes live in `package-lock.json`.
The generator expands date patterns, time zones on first use in the cell.
`casing.mjs` uses the Unicode 17.0.0
[combining classes](https://www.unicode.org/Public/17.0.0/ucd/extracted/DerivedCombiningClass.txt)
under the [Unicode license](../idna/LICENSE-Unicode).

## Locales

Numbers, plural rules, collation and dates work in every locale `src/intl` has a table for.
Lists and relative times format English only. Other locales format as English, the default locale.

`locales/<tag>.js` adds one locale to an image: plural rules, numbers, dates, relative time and
lists. Run it as a setup script after the Intl scripts, as the
[Intl guide](../../../site/src/content/intl.md) shows.

The directory holds ar, ar-EG, de, de-AT, en-GB, en-IN, es, fa, fr, hi, it, ja, ko, pl, pt,
pt-PT, ru, sl, sv, th, tr, zh and zh-Hant. `zh.js` also adds the Chinese calendar
names.

To ship another locale, add its tag to `extra` in `build.mjs` and run the generator.

```sh
# The calendar plugin and DateTimeFormat specify different peer patch levels.
cd src/lib/intl
npm ci --legacy-peer-deps
node build.mjs
```

Run the full Test262 corpus from the repository root. Scripts run in both modes unless the test specifies one.

```sh
# Use the Test262 revision in oracle.lock.
tools/images.sh realm esnext-intl
blood build src/apps/conform --release -o /tmp/conform
/tmp/conform suite vendor/test262 tests/test262/zembed-failures.txt --all
```
