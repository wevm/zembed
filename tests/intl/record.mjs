// Records tests/intl/parity.jsonl from djs's Intl parity suites: each case's source and the
// SHA-256 of the text Node prints for it. `zig build test:zig:sdk` runs every case on the Intl
// image and compares hashes, so Node, never Zembed, sets each expected value.
//
//   node tests/intl/record.mjs DJS/scripts/intl-num/intl-number.jsonl DJS/scripts/intl-loc/intl-locale.jsonl
//
// The suites come from djs's scripts/intl-num and scripts/intl-loc (nanocode 3696f9d0, MIT or
// Apache-2.0, Copyright Earendil Inc). Only the cases of the native formatter stay: numbers,
// plural rules, locales and canonicalization. A case's `tryf` helper becomes a global, since a
// cell evaluates `(0, eval)` text in the global scope, where a script's `const` is not visible.
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'

const skip = ['plural-list-relative', 'displaynames', 'segmenter', 'supported-values']
const out = [JSON.stringify({ node: process.version, icu: process.versions.icu, cldr: process.versions.cldr })]
for (const path of process.argv.slice(2)) {
  for (const line of readFileSync(path, 'utf8').split('\n')) {
    if (line === '') continue
    const c = JSON.parse(line)
    if (skip.some((s) => c.id.includes(s))) continue
    const src = c.src.replace('const tryf=', 'globalThis.tryf=')
    const text = execFileSync(process.execPath, ['-e', `globalThis.text=v=>process.stdout.write(v);${src}`], { encoding: 'utf8', maxBuffer: 64 << 20 })
    const sha256 = createHash('sha256').update(text, 'utf8').digest('hex')
    out.push(JSON.stringify({ id: c.id, sha256, src }))
  }
}
writeFileSync(new URL('parity.jsonl', import.meta.url), out.join('\n') + '\n')
