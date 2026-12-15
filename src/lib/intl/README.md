# Intl and Temporal images

`zig build -Dintl=true` records `runtime.js`, `collator.js` and `warm.js` in that order, and
`javascript({ lib: ['esnext.intl'] })` selects the result. `warm.js` parses the English date
patterns once, so each cell starts with them.
The [FormatJS](https://github.com/formatjs/formatjs) versions and integrity hashes live in `package-lock.json`.
The generator expands date patterns, time zones and collation pages on first use in the cell.

The image includes English display names. `build.mjs` lists the other locales for dates,
numbers, lists, plurals and relative time. `casing.mjs` uses the Unicode 17.0.0
[combining classes](https://www.unicode.org/Public/17.0.0/ucd/extracted/DerivedCombiningClass.txt)
under the [Unicode license](../idna/LICENSE-Unicode).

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
