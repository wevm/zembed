// Writes src/intl/data/<tag>.zint for each locale NumberFormat has data for, probing Node's ICU:
//   node src/intl/gen/numbers.mjs [tag...]
// A regional file leaves out each table equal to its parent's, and the reader takes the
// parent's table. Patterns mark the number with U+E000 (grouped in threes) or U+E001 (Indian
// grouping), the currency with U+E002, the minus sign with U+E003 and the percent sign with
// U+E004. Text patterns hold "{0}" for the number, and "" in a plural column means other's.
// Ported from djs's scripts/intl-num/gen.js and gen-numloc.js (nanocode 3696f9d0, MIT or
// Apache-2.0, Copyright Earendil Inc).
import * as fs from 'node:fs'
import * as collation from './collation.mjs'
import * as zint from './zint.mjs'

// The locales djs has number data for (data.rs NUM_LOCALES), with each regional one's parent.
export const locales = {
  en: '', 'en-GB': 'en', 'en-IN': 'en', 'en-CA': 'en', 'en-AU': 'en', 'en-CH': 'en', de: '',
  'de-AT': 'de', 'de-CH': 'de', 'de-LI': 'de', fr: '', 'fr-CA': 'fr', 'fr-CH': 'fr', 'fr-BE': 'fr',
  es: '', 'es-419': 'es', 'es-MX': 'es', it: '', 'it-CH': 'it', pt: '', 'pt-PT': 'pt', nl: '',
  'nl-BE': 'nl', ja: '', zh: '', 'zh-Hant': 'zh', 'zh-HK': 'zh-Hant', ko: '', ru: '', pl: '',
  tr: '', hi: '', id: '', vi: '', ar: '', 'ar-EG': 'ar', hu: '', nb: '', no: '', he: '', ta: '',
  sr: '', 'sr-Latn': 'sr', cs: '', uk: '', sv: '', da: '', ms: '', ro: '', bn: '', el: '', sw: '',
  ur: '', fil: '', ca: '', th: '', fi: '', fa: '', 'fa-AF': 'fa',
}
// Table ids, which src/intl/number.zig names.
const ids = { info: 1, symbols: 2, units: 5, per: 6, compound: 7, percentPer: 8, compact: 9, currency: 10 }
export const units = ['acre', 'bit', 'byte', 'celsius', 'centimeter', 'day', 'degree',
  'fahrenheit', 'fluid-ounce', 'foot', 'gallon', 'gigabit', 'gigabyte', 'gram', 'hectare', 'hour',
  'inch', 'kilobit', 'kilobyte', 'kilogram', 'kilometer', 'liter', 'megabit', 'megabyte', 'meter',
  'microsecond', 'mile', 'mile-scandinavian', 'milliliter', 'millimeter', 'millisecond', 'minute',
  'month', 'nanosecond', 'ounce', 'percent', 'petabyte', 'pound', 'second', 'stone', 'terabit',
  'terabyte', 'week', 'yard', 'year']
const cats = ['zero', 'one', 'two', 'few', 'many', 'other']
const displays = ['short', 'long', 'narrow']
const systems = ['latn', 'arab', 'arabext']
const samplesOf = [1, 2, 0, 3, 5, 11, 21, 22, 100, 1000000, 0.5, 1.5, 1.25, 7, 25, 4, 6, 9]

function samples(tag, options) {
  const ro = options ? new Intl.NumberFormat(tag, options).resolvedOptions() : {}
  const digits = options ? { minimumFractionDigits: ro.minimumFractionDigits, maximumFractionDigits: ro.maximumFractionDigits } : {}
  const pr = new Intl.PluralRules(tag, digits)
  const out = {}
  for (const n of samplesOf) {
    const c = pr.select(n)
    if (!(c in out)) out[c] = n
  }
  return out
}

function patterns(tag, options, sample) {
  const f = new Intl.NumberFormat(tag, options)
  const ro = f.resolvedOptions()
  const nf = new Intl.NumberFormat(tag, { minimumFractionDigits: ro.minimumFractionDigits, maximumFractionDigits: ro.maximumFractionDigits })
  return cats.map((c) => {
    if (!(c in sample)) return null
    const n = sample[c]
    const s = f.format(n)
    const num = nf.format(n)
    // ar names one and two without the number.
    if (!s.includes(num)) {
      if (c !== 'one' && c !== 'two') throw Error('no number in ' + s)
      return s
    }
    return s.replace(num, '{0}')
  })
}

// A category the options never reach takes many's, and one equal to other is "".
const fill = (p) => {
  const o = p[5] ?? p[4] ?? p.find((x) => x !== null)
  return p.map((x, i) => (i === 5 ? o : x === null || x === o ? '' : x))
}

const numberTypes = new Set(['integer', 'group', 'decimal', 'fraction'])
/** The pattern of formatToParts(1234567.5): grouping, signs and symbols as markers. */
function pattern(parts) {
  let out = ''
  let inNumber = false
  let integers = 0
  let first = 0
  for (const p of parts) {
    if (numberTypes.has(p.type)) {
      if (p.type === 'integer') {
        if (integers === 0) first = [...p.value].length
        integers += 1
      }
      if (!inNumber) out += '\u0000'
      inNumber = true
      continue
    }
    inNumber = false
    out += p.type === 'currency' ? '\ue002' : p.type === 'minusSign' ? '\ue003'
      : p.type === 'percentSign' ? '\ue004' : p.value
  }
  // 1,234,567 groups in threes and 12,34,567 as India does.
  const indian = integers === 3 && first === 2
  return out.replace('\u0000', indian ? '\ue001' : '\ue000')
}

function symbols(tag, nu) {
  const loc = tag + '-u-nu-' + nu
  const nf = (o) => new Intl.NumberFormat(loc, o)
  const parts = nf({}).formatToParts(1234567.5)
  const get = (p, type) => (p.find((x) => x.type === type) || { value: '' }).value
  const cur = (v, o) => nf({ style: 'currency', currency: 'EUR', currencyDisplay: 'narrowSymbol', ...o }).formatToParts(v)
  const curParts = cur(1234567.5)
  const plus = nf({ signDisplay: 'always' }).formatToParts(1)
  const sci = nf({ notation: 'scientific' }).formatToParts(-0.00123)
  return [nu, get(parts, 'decimal'), get(parts, 'group'), get(curParts, 'decimal'),
    get(curParts, 'group'), get(nf({}).formatToParts(-1), 'minusSign'), get(plus, 'plusSign'),
    get(nf({ style: 'percent' }).formatToParts(1), 'percentSign'), get(sci, 'exponentSeparator'),
    nf({}).format(NaN), get(nf({}).formatToParts(Infinity), 'infinity'),
    pattern(nf({}).formatToParts(-1234567.5)),
    pattern(curParts), pattern(cur(-1234567.5)),
    pattern(cur(1234567.5, { currencySign: 'accounting' })),
    pattern(cur(-1234567.5, { currencySign: 'accounting' })),
    pattern(nf({ style: 'percent', maximumFractionDigits: 1 }).formatToParts(12345.675)),
    pattern(nf({ style: 'percent', maximumFractionDigits: 1 }).formatToParts(-12345.675))]
}

function info(tag, parent) {
  const nf = new Intl.NumberFormat(tag)
  const sep = nf.formatRange(1, 2).slice(1, -1)
  const approx = nf.formatRange(5, 5).replace(nf.format(5), '')
  const p = new Intl.NumberFormat(tag, { style: 'percent', notation: 'compact' }).formatToParts(0.12)
  const i = p.findIndex((x) => x.type === 'unit')
  const gap = i > 0 && p[i - 1].type === 'literal' ? p[i - 1].value : ''
  const min2 = new Intl.NumberFormat(tag, { numberingSystem: 'latn' }).format(1234).length === 4 ? '1' : ''
  return [parent, nf.resolvedOptions().numberingSystem, sep, approx, gap, min2]
}

function unitTables(tag) {
  const sample = samples(tag)
  const rows = { units: [], per: [], compound: [] }
  for (let d = 0; d < 3; d++) {
    const own = {}
    units.forEach((u, ui) => {
      own[u] = patterns(tag, { style: 'unit', unit: u, unitDisplay: displays[d] }, sample)
      rows.units.push([ui, d, ...fill(own[u])])
    })
    const per = {}
    units.forEach((y, yi) => {
      for (const x of ['bit', 'byte', 'acre']) {
        if (x === y) continue
        const c = patterns(tag, { style: 'unit', unit: x + '-per-' + y, unitDisplay: displays[d] }, sample)
        const cand = cats.map((k, i) => (c[i] === null ? null : c[i].includes(own[x][i]) ? c[i].replace(own[x][i], '{0}') : undefined))
        const vals = [...new Set(cand.filter((v) => v !== null))]
        if (vals.length === 1 && vals[0] !== undefined) { per[y] = vals[0]; break }
      }
      if (per[y] === undefined) throw Error('no per pattern ' + tag + ' ' + y + ' ' + d)
      rows.per.push([yi, d, per[y]])
    })
    units.forEach((x, xi) => units.forEach((y, yi) => {
      if (x === y) return
      const c = patterns(tag, { style: 'unit', unit: x + '-per-' + y, unitDisplay: displays[d] }, sample)
      const same = cats.every((k, i) => c[i] === null || c[i] === per[y].replace('{0}', own[x][i]))
      if (!same) rows.compound.push([xi, yi, d, ...fill(c)])
    }))
  }
  // Where every percent-per-Y is one pattern, it is one row per display.
  rows.percentPer = []
  const pi = units.indexOf('percent')
  for (let d = 0; d < 3; d++) {
    const list = rows.compound.filter((r) => r[0] === pi && r[2] === d)
    if (!list.length) continue
    const k = JSON.stringify(list[0].slice(3))
    if (list.length !== units.length - 1 || list.some((r) => JSON.stringify(r.slice(3)) !== k)) {
      throw Error('percent-per not uniform ' + tag + d)
    }
    rows.percentPer.push([d, ...list[0].slice(3)])
    rows.compound = rows.compound.filter((r) => !(r[0] === pi && r[2] === d))
  }
  return rows
}

function compactTable(tag) {
  const rows = []
  for (const long of [0, 1]) {
    const f = new Intl.NumberFormat(tag, { notation: 'compact', compactDisplay: long ? 'long' : 'short', maximumFractionDigits: 2 })
    const plain = new Intl.NumberFormat(tag, { maximumFractionDigits: 2, useGrouping: 'min2' })
    const pr = new Intl.PluralRules(tag, { maximumFractionDigits: 2 })
    const digits = [...Array(10).keys()].map((d) => new Intl.NumberFormat(tag).format(d))
    const done = []
    for (let m = 3; m <= 20; m++) {
      const p2 = f.formatToParts(2 * 10 ** m)
      if (!p2.some((p) => p.type === 'compact')) continue
      const shown = Number([...p2.filter((p) => p.type === 'integer').map((p) => p.value).join('')]
        .map((c) => (digits.includes(c) ? digits.indexOf(c) : c)).join(''))
      const div = m - Math.round(Math.log10(shown / 2))
      const pats = {}
      for (const k of [2, 1.5, 3, 5, 11, 21, 22, 1.25, 7, 25, 1.01, 100, 101, 1.02, 1.03, 1.11, 1.21, 1.22, 1.55, 1.555]) {
        if (k * 10 ** (m - div) >= 10 ** (m - div + 1)) continue
        const n = k * 10 ** (m - div)
        const c = pr.select(n)
        if (c in pats) continue
        const s = f.format(k * 10 ** m)
        const num = plain.format(n)
        if (!s.includes(num)) continue
        pats[c] = s.replace(num, '{0}')
      }
      const one = f.format(10 ** m)
      const on = plain.format(10 ** (m - div))
      const c1 = pr.select(10 ** (m - div))
      let exact = ''
      // it's one is itself without the number (mille), and fr's only exactly 1 (millier).
      if (!one.includes(on) && f.format(-(10 ** m)) === '-' + one) pats[c1] = one
      else if (!one.includes(on)) exact = one
      else if (!(c1 in pats)) pats[c1] = one.replace(on, '{0}')
      else if (one.replace(on, '{0}') !== pats[c1]) exact = one.replace(on, '{0}')
      if (!Object.keys(pats).length) throw Error('no compact pattern ' + tag + ' ' + m)
      const same = done.find((r) => r.div === div && r.pats)
      if (same) cats.forEach((c, i) => { if (!(c in pats) && same.pats[i] !== null) pats[c] = same.pats[i] })
      const row = { div, pats: cats.map((c) => pats[c] ?? null) }
      done.push(row)
      rows.push([long, m, div, ...fill(row.pats), exact])
    }
  }
  return rows
}

// English also names the historic codes ICU knows, such as ADP, so the formatjs
// supportedValuesOf that probes NumberFormat lists what DisplayNames names.
function currencyCodes(tag) {
  if (tag !== 'en') return Intl.supportedValuesOf('currency')
  const names = new Intl.DisplayNames('en', { type: 'currency', fallback: 'none' })
  const codes = []
  const az = [...Array(26).keys()].map((i) => String.fromCharCode(65 + i))
  for (const a of az) for (const b of az) for (const c of az) {
    if (typeof names.of(a + b + c) === 'string') codes.push(a + b + c)
  }
  return codes
}

function currencyTable(tag) {
  const rows = []
  const sample = samples(tag)
  for (const code of currencyCodes(tag)) {
    const options = { style: 'currency', currency: code, currencyDisplay: 'name', minimumFractionDigits: 0, maximumFractionDigits: 3 }
    const names = fill(patterns(tag, options, sample))
    const sym = (cd) => new Intl.NumberFormat(tag, { style: 'currency', currency: code, currencyDisplay: cd })
      .formatToParts(1).find((x) => x.type === 'currency').value
    const digits = new Intl.NumberFormat('en', { style: 'currency', currency: code }).resolvedOptions().maximumFractionDigits
    rows.push([code, sym('symbol'), sym('narrowSymbol'), digits, ...names])
  }
  return rows
}

function tables(tag, parent) {
  const own = systems.slice()
  const nu = new Intl.NumberFormat(tag).resolvedOptions().numberingSystem
  if (!own.includes(nu)) own.push(nu)
  const u = unitTables(tag)
  return {
    info: [info(tag, parent)], symbols: own.map((n) => symbols(tag, n)), units: u.units,
    per: u.per, compound: u.compound, percentPer: u.percentPer, compact: compactTable(tag),
    currency: currencyTable(tag),
  }
}

const widths = { info: 6, symbols: 18, units: 8, per: 3, compound: 9, percentPer: 7, compact: 10, currency: 10 }
// Columns holding strings; the others hold numbers.
const strings = { info: [0, 1, 2, 3, 4, 5], symbols: [...Array(18).keys()], units: [2, 3, 4, 5, 6, 7],
  per: [2], compound: [3, 4, 5, 6, 7, 8], percentPer: [1, 2, 3, 4, 5, 6],
  compact: [3, 4, 5, 6, 7, 8, 9], currency: [0, 1, 2, 4, 5, 6, 7, 8, 9] }

// The key columns of the row tables.
const keys = { units: 2, per: 2, currency: 1 }

const cache = new Map()
const all = (tag) => {
  if (!cache.has(tag)) cache.set(tag, tables(tag, locales[tag]))
  return cache.get(tag)
}
const wanted = process.argv.slice(2).length ? process.argv.slice(2) : Object.keys(locales)
for (const tag of wanted) {
  const t = all(tag)
  const parent = locales[tag] ? all(locales[tag]) : null
  const file = zint.create({ kind: 1, icu: process.versions.icu, cldr: process.versions.cldr, tag })
  for (const [name, all] of Object.entries(t)) {
    const always = name === 'info' || name === 'symbols'
    // A row table keeps only the rows unlike its parent's, and the reader looks a missing
    // key up in the parent. A whole table replaces the parent's.
    const key = keys[name]
    const rows = parent && key ? all.filter((r) => {
      const twin = parent[name].find((p) => JSON.stringify(p.slice(0, key)) === JSON.stringify(r.slice(0, key)))
      return JSON.stringify(twin) !== JSON.stringify(r)
    }) : all
    if (!always && parent && (key ? rows.length === 0 : JSON.stringify(parent[name]) === JSON.stringify(rows))) continue
    const cells = []
    for (const row of rows) {
      if (row.length !== widths[name]) throw Error('row width ' + name)
      row.forEach((v, i) => cells.push(strings[name].includes(i) ? file.str(v) : v))
    }
    file.table(ids[name], widths[name], cells)
  }
  // The locale's collation tailorings ride in the same file, so a supplied file carries them.
  collation.tables(tag, file)
  const out = new URL('../data/' + tag + '.zint', import.meta.url)
  fs.writeFileSync(out, file.encode())
  process.stderr.write(tag + ' ' + fs.statSync(out).size + '\n')
}
