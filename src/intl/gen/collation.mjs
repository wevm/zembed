// Writes src/intl/data/collation.zint, the root collation every Collator shares, and exports
// `tables`, which src/intl/gen/numbers.mjs calls to add a locale's tailorings to its file:
//   node src/intl/gen/collation.mjs FractionalUCA_SHORT.txt
// The root comes from CLDR's FractionalUCA_SHORT.txt, the data ICU's root collator is built
// from, for the CLDR release of the Node that runs this script, such as
// https://raw.githubusercontent.com/unicode-org/cldr/release-48/common/uca/FractionalUCA_SHORT.txt
// Canonical decompositions and decimal digits come from Node's Unicode data, combining
// classes from src/lib/intl/combining.txt, and each locale's Han order from Node's ICU.
// Ported from djs's scripts/gen-collation.py, scripts/gen-han-order.js and the tailorings of
// crates/djs-core/src/builtins/intl/collate.rs (nanocode 3696f9d0, MIT or Apache-2.0,
// Copyright Earendil Inc).
//
// A root CE packs `primary rank << 16 | secondary rank << 7 | tertiary rank << 2 | case`,
// each rank dense in its level's weight order (0: none), case 0 lower, 1 mixed, 2 upper.
// `implicit` (0xFFFFFFFF) followed by `cp | tertiary rank << 21 | case << 26` stands for the
// implicit CE of cp. Every u32 takes two cells, the low half first.
import * as fs from 'node:fs'
import * as zint from './zint.mjs'

// Root table ids, which src/intl/collator.zig names.
const rootIds = { consts: 1, unified: 2, map: 3, contr: 4, seq: 5, pool: 6, prefix: 7, zeros: 8, han: 9, decomp: 10, dpool: 11, ccc: 12, groups: 13 }
// Locale table ids: the collation rows, two tail tables, three Han orders and ko's readings.
const ids = { rows: 80, tail: 81, tail2: 82, han: 83, han2: 84, han3: 85, syllables: 86 }
// Row flags, which src/intl/collator.zig names.
const flags = { tones: 1, vi: 2, ko: 4, hu: 8, dotted: 16, ignore: 32, upper: 64, after: 128, kana: 256 }

const u32 = (v) => [v & 0xffff, v >>> 16]

function root(path) {
  const src = fs.readFileSync(path, 'utf8').split('\n')
  const ent = []
  const prefix = []
  const unified = []
  for (const raw of src) {
    const m = raw.match(/^\[Unified_Ideograph (.*)\]/)
    if (m) for (const r of m[1].split(' ')) {
      const [a, b] = r.split('..')
      unified.push([parseInt(a, 16), parseInt(b ?? a, 16)])
    }
    const l = raw.split('#')[0].trim()
    if (!l || l.startsWith('[') || !l.includes(';')) continue
    const at = l.indexOf(';')
    const k = l.slice(0, at)
    const ces = [...l.slice(at + 1).matchAll(/\[([^\]]*)\]/g)].map((x) => x[1])
    if (k.includes('|')) prefix.push([k, ces])
    else ent.push([k.trim().split(/\s+/).map((x) => parseInt(x, 16)), ces])
  }
  const bytes = (s) => (s ? s.trim().split(/\s+/).map((x) => parseInt(x, 16)) : [])
  const fields = (c) => c.split(',').map((x) => x.trim())
  const P = new Set()
  const S = new Set()
  const T = new Set()
  for (const [, ces] of [...ent, ...prefix]) for (const c of ces) {
    const f = fields(c)
    if (f[0].startsWith('U+')) {
      S.add('05')
      T.add(f.length > 1 ? f[1] : '05')
      continue
    }
    P.add(f[0])
    S.add(f[1])
    T.add(f[2])
  }
  const padded = (s, n) => {
    const b = bytes(s)
    while (b.length < n) b.push(0)
    return b
  }
  const order = (n) => (x, y) => {
    const a = padded(x, n)
    const b = padded(y, n)
    for (let i = 0; i < n; i++) if (a[i] !== b[i]) return a[i] - b[i]
    return 0
  }
  const tmask = (t) => {
    const b = padded(t, 2)
    const v = (b[0] << 8) | b[1]
    return [v & 0x3f3f, (v >> 14) & 3]
  }
  const prank = new Map([...P].sort(order(4)).map((p, i) => [p, i]))
  const srank = new Map([...S].sort(order(2)).map((s, i) => [s, i]))
  const tvals = [...new Set([...T].map((t) => tmask(t)[0]))].sort((a, b) => a - b)
  const trank = new Map(tvals.map((v, i) => [v, i]))
  if (prank.get('') !== 0 || srank.get('') !== 0 || trank.get(0) !== 0) throw Error('rank 0')
  if (prank.size >= 65536 || srank.size >= 512 || trank.size > 32) throw Error('ranks')
  const lead = (p) => (p ? bytes(p)[0] : 0)
  // The script group of each lead byte, which reordering moves as a whole, as ICU does.
  const leadGroup = new Map()
  for (const l of src) {
    const m = l.match(/^\[top_byte\t([0-9A-F]{2})\t([A-Z][a-z]{3})/)
    if (m) leadGroup.set(parseInt(m[1], 16), m[2])
  }
  const groups = new Map()
  for (const [p, r] of prank) {
    const g = p && leadGroup.get(lead(p))
    if (!g) continue
    const range = groups.get(g) ?? [r, r]
    groups.set(g, [Math.min(range[0], r), Math.max(range[1], r)])
  }
  let varTop = 0
  let trail = Infinity
  for (const [p, r] of prank) {
    if (p && lead(p) <= 0x0b) varTop = Math.max(varTop, r)
    if (p && lead(p) >= 0xe5) trail = Math.min(trail, r)
  }
  const pack = (c) => {
    const f = fields(c)
    if (f[0].startsWith('U+')) {
      const cp = parseInt(f[0].slice(2), 16)
      const [t, k] = tmask(f.length > 1 ? f[1] : '05')
      return [0xffffffff, (cp | (trank.get(t) << 21) | (k << 26)) >>> 0]
    }
    const [t, k] = tmask(f[2])
    return [((prank.get(f[0]) << 16) | (srank.get(f[1]) << 7) | (trank.get(t) << 2) | k) >>> 0]
  }
  const pool = []
  const intern = (words) => {
    // Reuse an earlier identical run of words.
    const n = words.length
    outer: for (let i = 0; i + n <= pool.length; i++) {
      for (let j = 0; j < n; j++) if (pool[i + j] !== words[j]) continue outer
      return i
    }
    pool.push(...words)
    return pool.length - n
  }
  const singles = ent.filter(([c]) => c.length === 1).map(([c, ces]) => [c[0], ces]).sort((a, b) => a[0] - b[0])
  const contr = ent.filter(([c]) => c.length > 1).sort((a, b) => {
    if (a[0][0] !== b[0][0]) return a[0][0] - b[0][0]
    if (a[0].length !== b[0].length) return b[0].length - a[0].length
    for (let i = 0; i < a[0].length; i++) if (a[0][i] !== b[0][i]) return a[0][i] - b[0][i]
    return 0
  })
  const map = []
  for (let i = 0; i < singles.length;) {
    const [cp, ces] = singles[i]
    const words = ces.flatMap(pack)
    if (words.length === 1 && words[0] !== 0xffffffff) {
      // A run: consecutive code points whose single CEs step the primary by 1 (or 0).
      let j = i + 1
      let step = null
      while (j < singles.length && j - i < 512) {
        const [cq, cs] = singles[j]
        const ws = cs.flatMap(pack)
        if (cq !== cp + (j - i) || ws.length !== 1) break
        const d = ws[0] - words[0]
        const want = (j - i) * 65536
        if (step === null && (d === 0 || d === 65536)) step = d === 0 ? 0 : 1
        if (!((step === 1 && d === want) || (step === 0 && d === 0))) break
        j++
      }
      const kind = step === null || step === 1 ? 0 : 1
      map.push([(cp * 2048 + kind * 512 + (j - i - 1)) >>> 0, words[0]])
      i = j
      continue
    }
    if (words.length >= 32) throw Error('long expansion')
    map.push([(cp * 2048 + 2 * 512) >>> 0, ((intern(words) << 5) | words.length) >>> 0])
    i++
  }
  const seq = []
  const contractions = []
  for (const [cps, ces] of contr) {
    const words = ces.flatMap(pack)
    if (cps.length >= 8 || words.length >= 32) throw Error('long contraction')
    contractions.push([((seq.length << 3) | cps.length) >>> 0, ((intern(words) << 5) | words.length) >>> 0])
    seq.push(...cps)
  }
  const pre = []
  for (const [k, ces] of prefix) {
    const [a, c] = k.split('|').map((x) => parseInt(x.trim(), 16))
    pre.push([c, a, pack(ces[0])[0]])
  }
  pre.sort((x, y) => x[0] - y[0] || x[1] - y[1])
  const zero = singles.find(([c]) => c === 0x30)
  const digitZero = pack(zero[1][0])[0] >>> 16
  // Han in radical-stroke order (CLDR root's implicit order): runs of code points whose
  // positions are consecutive, by start: (start - 0x3400) | position << 18 in 40 bits.
  const radical = []
  for (const l of src) {
    if (!l.startsWith('[radical') || !l.includes(':')) continue
    const body = [...l.slice(l.indexOf(':') + 1, l.lastIndexOf(']'))]
    for (let i = 0; i < body.length;) {
      const a = body[i].codePointAt(0)
      if (i + 2 < body.length && body[i + 1] === '-') {
        for (let c = a; c <= body[i + 2].codePointAt(0); c++) radical.push(c)
        i += 3
      } else {
        radical.push(a)
        i += 1
      }
    }
  }
  const position = new Map(radical.map((c, n) => [c, n]))
  if (position.size !== unified.reduce((n, [a, b]) => n + b - a + 1, 0)) throw Error('radical order')
  const han = []
  let prev = -2
  for (const c of [...position.keys()].sort((a, b) => a - b)) {
    if (c === prev + 1 && position.get(c) === position.get(prev) + 1) {
      prev = c
      continue
    }
    const v = (c - 0x3400) + position.get(c) * 2 ** 18
    han.push(v % 65536, Math.floor(v / 65536) % 65536, Math.floor(v / 2 ** 32))
    prev = c
  }
  return { varTop, trail, common: [srank.get('05'), trank.get(0x0500)], digitZero, unified, map, contractions, seq, pool, pre, han, groups }
}

// The zero of each run of ten decimal digits.
function zeros() {
  const out = []
  for (let c = 0; c < 0x110000; c++) {
    if (!/\p{Nd}/u.test(String.fromCodePoint(c))) continue
    if (out.length === 0 || c - out[out.length - 1] >= 10) out.push(c)
  }
  return out
}

// Canonical decompositions (full, as NFD gives them) except the algorithmic Hangul ones.
function decompositions() {
  const rows = []
  const pool = []
  for (let c = 0; c < 0x110000; c++) {
    if ((c >= 0xd800 && c < 0xe000) || (c >= 0xac00 && c <= 0xd7a3)) continue
    const s = String.fromCodePoint(c)
    const d = [...s.normalize('NFD')].map((x) => x.codePointAt(0))
    if (d.length === 1 && d[0] === c) continue
    rows.push(c & 0xffff, (c >>> 16) | (d.length << 8), pool.length / 2)
    for (const x of d) pool.push(...u32(x))
  }
  return { rows, pool }
}

// Ranges of code points with one nonzero canonical combining class: start, length, class.
function combining() {
  const text = fs.readFileSync(new URL('../../lib/intl/combining.txt', import.meta.url), 'utf8')
  const ranges = []
  for (const line of text.split('\n')) {
    const m = line.match(/^([0-9A-F]+)(?:\.\.([0-9A-F]+))?\s*;\s*(\d+)/)
    if (!m || m[3] === '0') continue
    const a = parseInt(m[1], 16)
    const b = parseInt(m[2] ?? m[1], 16)
    const last = ranges[ranges.length - 1]
    if (last && last[0] + last[1] === a && last[2] === +m[3]) last[1] += b - a + 1
    else ranges.push([a, b - a + 1, +m[3]])
  }
  return ranges.sort((x, y) => x[0] - y[0])
}

function writeRoot(path) {
  const r = root(path)
  const file = zint.create({ kind: 3, icu: process.versions.icu, cldr: process.versions.cldr, tag: 'collation' })
  file.table(rootIds.consts, 5, [r.varTop, r.trail, r.common[0], r.common[1], r.digitZero])
  file.table(rootIds.unified, 4, r.unified.flatMap(([a, b]) => [...u32(a), ...u32(b)]))
  file.table(rootIds.map, 4, r.map.flatMap(([a, b]) => [...u32(a), ...u32(b)]))
  file.table(rootIds.contr, 4, r.contractions.flatMap(([a, b]) => [...u32(a), ...u32(b)]))
  file.table(rootIds.seq, 2, r.seq.flatMap(u32))
  file.table(rootIds.pool, 2, r.pool.flatMap(u32))
  file.table(rootIds.prefix, 6, r.pre.flatMap(([c, a, w]) => [...u32(c), ...u32(a), ...u32(w)]))
  file.table(rootIds.zeros, 2, zeros().flatMap(u32))
  file.table(rootIds.han, 3, r.han)
  const d = decompositions()
  file.table(rootIds.decomp, 3, d.rows)
  file.table(rootIds.dpool, 2, d.pool)
  file.table(rootIds.ccc, 4, combining().flatMap(([a, n, k]) => [...u32(a), n, k]))
  // Script groups: the code's two halves as ASCII pairs, then the first and last primary rank.
  const code = (g) => [g.charCodeAt(0) | (g.charCodeAt(1) << 8), g.charCodeAt(2) | (g.charCodeAt(3) << 8)]
  file.table(rootIds.groups, 4, [...r.groups].flatMap(([g, [a, b]]) => [...code(g), a, b]))
  const out = new URL('../data/collation.zint', import.meta.url)
  fs.writeFileSync(out, file.encode())
  process.stderr.write(`collation.zint ${fs.statSync(out).size} bytes: map ${r.map.length}, contractions ` +
    `${r.contractions.length}, pool ${r.pool.length}, han runs ${r.han.length / 3}\n`)
}

// One tailored letter: seq sorts by the primary of `after` (a lowercase ASCII letter, whose
// tertiary weights it takes), n places after it (0: the same primary), with sec added to its
// secondary weight and ter to its tertiary weight. With an anchor, it sorts n places after the
// primary just before the anchor's instead. An expansion row sorts seq as the letters of `exp`.
// The Nordic letters sort after every Latin letter, just before ǀ (CLDR's &[before 1]ǀ).
const nordic = (rows) => rows.map(([seq, n, sec, ter]) => [seq, 'z', n, sec, '', 0x1c0, ter])
// da: aa sorts as å, a tertiary difference after it (<å<<<Å<<<aa<<<Aa<<<AA). nb: a secondary
// difference after it (<å<<<Å<<aa<<<Aa<<<AA), as ICU 78 compares them.
const aa = ['aa', 3, 0, 32]
const nbAa = ['aa', 3, 1, 0]
const sv = [...nordic([['å', 1, 0], ['ä', 2, 0], ['æ', 2, 1], ['ę', 2, 2], ['ö', 3, 0], ['ø', 3, 1], ['ő', 3, 2],
  ['œ', 3, 3], ['ô', 3, 4]]), ['ü', 'y', 0, 1], ['ű', 'y', 0, 2]]
const fi = [...nordic([['å', 1, 0], ['ä', 2, 0], ['æ', 2, 1], ['ö', 3, 0], ['ø', 3, 1]]), ['ü', 'y', 0, 1]]
const da = [...nordic([['æ', 1, 0], ['ä', 1, 1], ['ø', 2, 0], ['ö', 2, 1], ['ő', 2, 2], ['å', 3, 0], aa]),
  ['ü', 'y', 0, 1], ['ű', 'y', 0, 2]]
const nb = [...nordic([['æ', 1, 0], ['ä', 1, 1], ['ę', 1, 2], ['ø', 2, 0], ['ö', 2, 1], ['ő', 2, 2], ['œ', 2, 3],
  ['å', 3, 0], nbAa]), ['ü', 'y', 0, 1], ['ű', 'y', 0, 2]]
// ar: the Arabic-Indic digits equal the ASCII ones.
const ar = [...'٠١٢٣٤٥٦٧٨٩'].map((d, i) => [d, String(i), 0, 0])
const es = [['ñ', 'n', 1, 0]]
const esTrad = [['ch', 'c', 1, 0], ['ll', 'l', 1, 0], ['ñ', 'n', 1, 0]]
const tr = [['ç', 'c', 1, 0], ['ğ', 'g', 1, 0], ['ı', 'h', 1, 0], ['ö', 'o', 1, 0], ['ş', 's', 1, 0], ['ü', 'u', 1, 0]]
const cs = [['č', 'c', 1, 0], ['ch', 'h', 1, 0], ['ř', 'r', 1, 0], ['š', 's', 1, 0], ['ž', 'z', 1, 0]]
const hu = [['cs', 'c', 1, 0], ['dzs', 'd', 2, 0], ['dz', 'd', 1, 0], ['gy', 'g', 1, 0], ['ly', 'l', 1, 0],
  ['ny', 'n', 1, 0], ['sz', 's', 1, 0], ['ty', 't', 1, 0], ['zs', 'z', 1, 0], ['ö', 'o', 1, 0], ['ő', 'o', 1, 1],
  ['ü', 'u', 1, 0], ['ű', 'u', 1, 1]]
const ro = [['ă', 'a', 1, 0], ['â', 'a', 2, 0], ['î', 'i', 1, 0], ['ș', 's', 1, 0], ['ş', 's', 1, 0], ['ț', 't', 1, 0], ['ţ', 't', 1, 0]]
const vi = [['ă', 'a', 1, 0], ['â', 'a', 2, 0], ['đ', 'd', 1, 0], ['ê', 'e', 1, 0], ['ô', 'o', 1, 0], ['ơ', 'o', 2, 0], ['ư', 'u', 1, 0]]
const fil = [['ñ', 'n', 1, 0], ['ng', 'n', 2, 0]]
const pl = [['ą', 'a', 1, 0], ['ć', 'c', 1, 0], ['ę', 'e', 1, 0], ['ł', 'l', 1, 0], ['ń', 'n', 1, 0], ['ó', 'o', 1, 0],
  ['ś', 's', 1, 0], ['ź', 'z', 1, 0], ['ż', 'z', 2, 0]]
// de-u-co-phonebk: the umlauts expand to their base letter and e.
const phonebk = [['ä', '', 0, 0, 'ae'], ['ö', '', 0, 0, 'oe'], ['ü', '', 0, 0, 'ue']]

// Each language's collations: name, flags, reorder groups, tail, Han order. A missing
// `search` row searches with the standard row. Han orders: [table, locale for Node].
const hanZh = ['han', 'zh']
const hanStroke = ['han2', 'zh-Hant']
const hanZhuyin = ['han3', 'zh-u-co-zhuyin']
const zhRows = (standard) => [
  ['standard', flags.tones, 'Hani', null, standard], ['pinyin', flags.tones, 'Hani', null, hanZh],
  ['stroke', flags.tones, 'Hani', null, hanStroke], ['zhuyin', flags.tones, 'Hani', null, hanZhuyin],
  ['unihan', flags.tones, 'Hani', null, null], ['search', 0, '', null, null],
]
const plain = [['standard', 0, '', null, null]]
const rootSearch = (rows) => [...rows, ['search', 0, '', null, null]]
const collations = {
  en: plain, fr: plain, it: plain, pt: plain, nl: plain, ca: plain, sw: plain, id: plain,
  de: [['standard', 0, '', null, null], ['phonebk', 0, '', phonebk, null], ['search', 0, '', phonebk, null]],
  es: [['standard', 0, '', es, null], ['trad', 0, '', esTrad, null]],
  sv: [['standard', 0, '', sv, null]], fi: [['standard', 0, '', fi, null]],
  da: [['standard', flags.upper, '', da, null], ['search', 0, '', da, null]],
  nb: [['standard', 0, '', nb, null]], no: [['standard', 0, '', nb, null]],
  tr: [['standard', flags.dotted, '', tr, null]],
  cs: rootSearch([['standard', 0, '', cs, null]]), pl: rootSearch([['standard', 0, '', pl, null]]),
  hu: rootSearch([['standard', flags.hu, '', hu, null]]), ro: rootSearch([['standard', 0, '', ro, null]]),
  vi: rootSearch([['standard', flags.vi, '', vi, null]]), fil: rootSearch([['standard', 0, '', fil, null]]),
  ru: rootSearch([['standard', 0, 'Cyrl', null, null]]), uk: rootSearch([['standard', 0, 'Cyrl', null, null]]),
  el: rootSearch([['standard', 0, 'Grek', null, null]]), he: rootSearch([['standard', 0, 'Hebr', null, null]]),
  ar: [['standard', 0, 'Arab', ar, null], ['search', 0, '', ar, null]], th: rootSearch([['standard', flags.ignore, 'Thai', null, null]]),
  zh: zhRows(hanZh), 'zh-Hant': zhRows(hanStroke),
  ja: rootSearch([['standard', flags.after | flags.kana, 'Kana Hani', null, ['han', 'ja']],
    ['unihan', flags.after | flags.kana, 'Kana Hani', null, ['han', 'ja']]]),
  ko: rootSearch([['standard', flags.ko, 'Hang Hani', null, ['han', 'ko']]]),
}

const unifiedHan = () => {
  const out = []
  for (const [a, b] of [[0x3400, 0x4dbf], [0x4e00, 0x9fff], [0xf900, 0xfaff], [0x20000, 0x323af]]) {
    for (let c = a; c <= b; c++) if (/\p{Unified_Ideograph}/u.test(String.fromCodePoint(c))) out.push(String.fromCodePoint(c))
  }
  return out
}

// A Han order as u16 cells: a flag (1: a dense rank for each of U+4E00..U+9FFF follows,
// 0xFFFF for untailored), the count of tailored code points, then (code point low, high,
// rank) for the rest, by code point. Untailored Han sort after the tailored ones.
function hanCells(rank) {
  const inU = [...rank.keys()].filter((c) => c >= 0x4e00 && c <= 0x9fff).length
  const dense = inU * 4 > 0x5200 * 2
  const cells = [dense ? 1 : 0, rank.size]
  if (dense) {
    const d = new Array(0x5200).fill(0xffff)
    for (const [c, r] of rank) if (c >= 0x4e00 && c <= 0x9fff) d[c - 0x4e00] = r
    cells.push(...d)
  }
  const rest = [...rank].filter(([c]) => !(dense && c >= 0x4e00 && c <= 0x9fff)).sort((a, b) => a[0] - b[0])
  for (const [c, r] of rest) cells.push(c & 0xffff, c >>> 16, r)
  return cells
}

const hanCache = new Map()
// The tailored Han of a locale's collation: those before the longest suffix in root order.
function hanOrder(locale) {
  if (hanCache.has(locale)) return hanCache.get(locale)
  const han = unifiedHan()
  const rootPos = new Map([...han].sort(new Intl.Collator('und').compare).map((s, i) => [s, i]))
  const col = new Intl.Collator(locale)
  const s = [...han].sort(col.compare)
  for (let i = 1; i < s.length; i++) if (col.compare(s[i - 1], s[i]) === 0) throw Error(locale + ': tie')
  let k = s.length - 1
  while (k > 0 && rootPos.get(s[k - 1]) < rootPos.get(s[k])) k--
  const tailored = s.slice(0, k).map((x) => x.codePointAt(0))
  if (tailored.length >= 0xffff) throw Error('too many tailored Han')
  const cells = hanCells(new Map(tailored.map((c, i) => [c, i])))
  hanCache.set(locale, cells)
  return cells
}

// ko: Han with a Hangul reading, in ko order, and per rank its syllable (from U+AC00) and its
// place among that syllable's Han. They sort a secondary difference after the syllable.
function koOrder() {
  const col = new Intl.Collator('ko')
  const base = new Intl.Collator('ko', { sensitivity: 'base' })
  const syl = []
  for (let x = 0xac00; x <= 0xd7a3; x++) syl.push(String.fromCodePoint(x))
  const reading = (h) => {
    let lo = 0
    let hi = syl.length
    while (lo < hi) {
      const mid = (lo + hi) >> 1
      const c = base.compare(h, syl[mid])
      if (c === 0) return mid
      if (c < 0) hi = mid
      else lo = mid + 1
    }
    return -1
  }
  const read = new Map()
  for (const h of unifiedHan()) {
    const r = reading(h)
    if (r >= 0) read.set(h, r)
  }
  const tailored = [...read.keys()].sort(col.compare)
  const syllables = []
  tailored.forEach((h, i) => {
    const s = read.get(h)
    const k = i > 0 && syllables[(i - 1) * 2] === s ? syllables[(i - 1) * 2 + 1] + 1 : 0
    if (i > 0 && syllables[(i - 1) * 2] > s) throw Error('ko: readings out of order')
    syllables.push(s, k)
  })
  return { han: hanCells(new Map(tailored.map((h, i) => [h.codePointAt(0), i]))), syllables }
}

/** Adds the collation tables of locale `tag` to `file`, a zint file under construction. */
export function tables(tag, file) {
  const rows = collations[tag]
  if (!rows) return
  const tails = []
  const hans = new Map()
  const cells = []
  for (const [name, flag, reorder, tail, han] of rows) {
    let tailId = 0
    if (tail) {
      let at = tails.indexOf(tail)
      if (at < 0) at = tails.push(tail) - 1
      tailId = at === 0 ? ids.tail : ids.tail2
    }
    let hanId = 0
    if (han) {
      hans.set(han[0], han[1])
      hanId = ids[han[0]]
    }
    // The groups by their first script code, as the root names them: Kana's group is Hira's.
    cells.push(file.str(name), flag, file.str(reorder.replace('Kana', 'Hira')), tailId, hanId)
  }
  file.table(ids.rows, 5, cells)
  tails.forEach((tail, i) => {
    const t = []
    for (const [seq, after, n, sec, exp, anchor, ter] of tail) {
      // The sequence in NFD, and the uppercase of its first code point, which matches too.
      const nfd = seq.normalize('NFD')
      const upper = String.fromCodePoint(nfd.codePointAt(0)).toUpperCase()
      t.push(file.str(nfd), upper.length === 1 ? upper.codePointAt(0) : 0, after ? after.codePointAt(0) : 0, n, sec,
        file.str(exp ?? ''), anchor ?? 0, ter ?? 0)
    }
    file.table(i === 0 ? ids.tail : ids.tail2, 8, t)
  })
  for (const [name, locale] of hans) {
    if (locale === 'ko') {
      const ko = koOrder()
      file.table(ids[name], 1, ko.han)
      file.table(ids.syllables, 2, ko.syllables)
    } else if (tag !== 'zh-Hant') file.table(ids[name], 1, hanOrder(locale))
  }
}

if (import.meta.main && process.argv[2]) writeRoot(process.argv[2])
