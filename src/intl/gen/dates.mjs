// Adds DateTimeFormat's tables to the locale files and writes src/intl/data/zones.zint:
//   node src/intl/gen/dates.mjs DJS
// DJS is a checkout of djs (nanocode 3696f9d0, crates/patches/djs, MIT or Apache-2.0, Copyright
// Earendil Inc). Its generators scripts/intl-dtf, intl-cal and intl-tz probe Node's ICU 78.3
// into the Rust tables this script reads (crates/djs-core/src/builtins/intl: date/locales.rs,
// date/calendar_data.rs, date/range_data.rs, tzdata.rs and data.rs). Each locale file keeps
// its number tables and string ids, and takes the date tables after them, so run this after
// numbers.mjs. src/intl/datedata.zig names every table and column written here.
import * as fs from 'node:fs'
import * as rust from './rust.mjs'
import * as zint from './zint.mjs'

const djs = process.argv[2] + '/crates/djs-core/src/builtins/intl/'
const dir = new URL('../data/', import.meta.url)
const none = 0xffff
const same = 0xfffe
const ids = {
  names: 20, keys: 21, rows: 22, styles: 23, timezEx: 24, weekdayEx: 25, zones: 26, local: 27,
  enDate: 28, enTime: 29, enStyle: 30, enZones: 31, enAlt: 32,
  calInfo: 40, calNames: 41,
  rangeInfo: 50, rangeKeys: 51, rangeRows: 52, rangePairs: 53,
  tzZones: 60, tzAliases: 61, tzIndex: 62, tzHistory: 63, tzTupleAt: 64, tzTuples: 65,
  tzNames: 66, tzLocales: 67, tzMeta: 68, chinese: 70, dangi: 71, umalqura: 72, islamic: 73,
}
// The file each of djs's date locales goes to, by its first tag. Amharic has no number file.
const fileOf = { 'zh-TW': ['zh-Hant'], nb: ['nb', 'no'], am: [] }

const dates = rust.read(djs + 'date/locales.rs')
const cals = rust.read(djs + 'date/calendar_data.rs')
const ranges = rust.read(djs + 'date/range_data.rs')
const tz = rust.read(djs + 'tzdata.rs')
const base = rust.read(djs + 'data.rs')

const utf8 = (s) => Buffer.from(s, 'utf8')
/** The strings of a pool that is one text and the byte offset where each string ends. */
function pool(text, ends) {
  const b = utf8(text)
  return ends.map((e, i) => b.toString('utf8', i === 0 ? 0 : ends[i - 1], e))
}
const dtfPatterns = pool(dates.DTF_PATTERNS_TEXT, dates.DTF_PATTERNS_ENDS)
const dtfStrings = pool(dates.DTF_STRINGS_TEXT, dates.DTF_STRINGS_ENDS)
const rangePatterns = pool(ranges.RANGE_PATTERNS_TEXT, ranges.RANGE_PATTERNS_ENDS)

/** A locale file reopened with its strings and tables, ready for more tables. */
function reopen(tag) {
  const path = new URL(tag + '.zint', dir)
  const old = zint.read(fs.readFileSync(path))
  const file = zint.create(old.options)
  for (const s of old.strings) file.str(s)
  // Ids from 80 hold collation, which numbers.mjs writes. Only the date range is rewritten.
  for (const t of old.tables) if (t.id < ids.names || t.id >= 80) file.table(t.id, t.columns, t.cells)
  // Rows of 16 pattern cells, each distinct row once per file.
  const rows = []
  const rowIndex = new Map()
  const row = (cells) => {
    const k = cells.join(',')
    if (!rowIndex.has(k)) {
      rowIndex.set(k, rows.length)
      rows.push(cells)
    }
    return rowIndex.get(k)
  }
  return { path, file, rows, row }
}

const pat = (f, s) => (s === null || s === undefined ? none : f.str(s))
const dtfPat = (f, i) => (i === none ? none : f.str(dtfPatterns[i]))
const calPat = (f, i) => (i === none ? none : f.str(cals.CAL_PATTERNS[i]))

/** Rows of djs's 16-cell row table, as the file's own row indices. */
function remap(o, keys, rows, cell) {
  return keys.map((k) => o.row(rows[k].map((c) => cell(o.file, c))))
}

function addDateLocale(o, l) {
  const f = o.file
  const n = [...l.months.flat(), ...l.days.flat(), ...l.eras.flat(), ...l.ampm, ...l.periods.flat(),
    ...l.style_glue, ...l.glue, ...l.gmt]
  if (n.length !== 210) throw Error('names of ' + l.tags[0])
  f.table(ids.names, n.length, n.map((s) => f.str(s)))
  const keys = [l.date, l.datez, l.time, l.timez].flatMap((t) => remap(o, t, dates.DTF_ROWS, dtfPat))
  f.table(ids.keys, keys.length, keys)
  const styles = [...l.style_date, ...l.style_time.flat()].map((i) => dtfPat(f, i))
  f.table(ids.styles, styles.length, styles)
  const ex = l.timez_ex.flatMap((list, kind) => list.flatMap((e) => [kind, e[0], dtfPat(f, e[1])]))
  f.table(ids.timezEx, 3, ex)
  f.table(ids.weekdayEx, 2, l.weekday_ex.flatMap((e) => [e[0], dtfPat(f, e[1])]))
  f.table(ids.zones, 8, l.zones.map((s) => (s === none ? none : f.str(dtfStrings[s]))))
}

function addCalendars(o, key) {
  const f = o.file
  const info = []
  const names = []
  for (const c of cals.CAL_LOCALES.filter((c) => c.key === key)) {
    const m = c.months[0].length
    const e = c.eras[0].length
    const at = names.length
    names.push(...c.months.flat(), ...c.eras.flat(), ...c.years)
    const t = c.time
    const time = t ? [...remap(o, t.time, cals.CAL_ROWS, calPat), ...remap(o, t.timez, cals.CAL_ROWS, calPat)] : new Array(378).fill(0)
    const tstyles = t ? t.styles.flat().map((i) => calPat(f, i)) : new Array(28).fill(none)
    info.push(c.cal, t ? 1 : 0, f.str(c.leap), ...c.glue.map((s) => f.str(s)), ...c.style_glue.map((s) => f.str(s)),
      ...c.styles.map((i) => calPat(f, i)), at, m, at + 6 * m, e, at + 6 * m + 3 * e, c.years.length,
      ...remap(o, c.date, cals.CAL_ROWS, calPat), ...remap(o, c.datez, cals.CAL_ROWS, calPat), ...time, ...tstyles)
  }
  if (info.length === 0) return
  f.table(ids.calInfo, 535, info)
  f.table(ids.calNames, 1, names.map((s) => f.str(s)))
}

// The row offsets of each region of a range locale's rows (date/range.rs): which hold
// patterns and which hold interval entries.
const regions = (() => {
  const sizes = [['DP', 864, 'p'], ['TP', 7 * 3024, 'p'], ['DATE', 864 * 4, 'e'], ['TIME', 7 * 252 * 5, 'e'],
    ['STYLE', 16 + 224 + 896, 'e'], ['TPF', 7 * 3024, 'p'], ['DPN', 864, 'p'], ['DZ', 6 * 864 * 4, 'e'],
    ['TPS', 7 * 3024, 'p'], ['DPI', 864 * 4, 'p'], ['DPIH', 864 * 4, 'p'], ['DPIH12', 864 * 4, 'p']]
  let at = 0
  return sizes.map(([name, cells, kind]) => {
    const r = { name, at, rows: Math.ceil(cells / 16), kind }
    at += r.rows
    return r
  })
})()

function addRange(o, l) {
  const f = o.file
  const rows = []
  const pairs = []
  const pairIndex = new Map()
  const pair = (i) => {
    const [a, b] = ranges.RANGE_PAIRS[i]
    const k = a + ',' + b
    if (!pairIndex.has(k)) {
      pairIndex.set(k, pairs.length / 2)
      pairs.push(f.str(rangePatterns[a]), f.str(rangePatterns[b]))
    }
    return pairIndex.get(k)
  }
  const keys = []
  const rowIndex = new Map()
  for (const r of regions) {
    for (let i = 0; i < r.rows; i++) {
      const cells = ranges.RANGE_ROWS[l.rows[r.at + i]].map((c) => {
        if (c === none || c === same) return c
        return r.kind === 'p' ? f.str(rangePatterns[c]) : pair(c)
      })
      const k = cells.join(',')
      if (!rowIndex.has(k)) {
        rowIndex.set(k, rows.length)
        rows.push(cells)
      }
      keys.push(rowIndex.get(k))
    }
  }
  if (keys.length !== l.rows.length) throw Error('range rows')
  if (pairs.length / 2 >= same) throw Error('too many range pairs')
  f.table(ids.rangeInfo, 6, [l.sep, ...l.glue, l.gm].map((s) => f.str(s)))
  f.table(ids.rangeKeys, keys.length, keys)
  f.table(ids.rangeRows, 16, rows.flat())
  f.table(ids.rangePairs, 2, pairs)
}

function finish(o) {
  if (o.rows.length > 0) o.file.table(ids.rows, 16, o.rows.flat())
  const s = o.file.str('')
  if (s !== 0) throw Error('string 0')
  const bytes = o.file.encode()
  if (bytes.readUInt32LE(72) >= none) throw Error('too many strings in ' + o.path)
  fs.writeFileSync(o.path, bytes)
  return bytes.length
}

const rangeOf = new Map(ranges.RANGE_LOCALES.map((r, i) => [i, r]))
const written = {}
dates.DATE_LOCALES.forEach((l, i) => {
  const key = l.tags[0]
  for (const tag of fileOf[key] ?? [key]) {
    const o = reopen(tag)
    addDateLocale(o, l)
    addCalendars(o, key)
    if (i + 1 < ranges.RANGE_LOCALES.length) addRange(o, rangeOf.get(i))
    written[tag] = finish(o)
  }
})

// English formats from data.rs's tables, with en-US's ranges and calendars.
{
  const o = reopen('en')
  const f = o.file
  const p = (i) => (i === none ? none : f.str(base.PATTERNS[i]))
  f.table(ids.enDate, 864, base.DATE_PATTERNS.map(p))
  f.table(ids.enTime, 1728, base.TIME_PATTERNS.map(p))
  f.table(ids.enStyle, 20, base.STYLE_PATTERNS.map((i) => f.str(base.PATTERNS[i])))
  f.table(ids.enZones, 6, base.ZONES.flatMap((z) => z[2].map((i) => f.str(base.ZONE_NAMES[i]))))
  f.table(ids.enAlt, 3, dates.EN_GENERIC_ALT.flatMap((a) => [a[0], f.str(dtfStrings[a[1]]), f.str(dtfStrings[a[2]])]))
  addCalendars(o, 'en')
  addRange(o, ranges.RANGE_LOCALES[ranges.RANGE_LOCALES.length - 1])
  written.en = finish(o)
}
// en-CA has no date locale, only its own numeric patterns (data.rs LOCALE_DATES).
for (const l of base.LOCALE_DATES) {
  if (l[0] !== 'en-CA') continue
  const o = reopen('en-CA')
  o.file.table(ids.local, 6, [l[1], l[2], l[3], l[4], l[5][0], l[5][1]].map((s) => o.file.str(s)))
  written['en-CA'] = finish(o)
}

// The shared tables: zones and their rules, the history of offsets and names since 1800, and
// the lunisolar and hijri years.
{
  const f = zint.create({ kind: 2, icu: '78.3', cldr: '48.0', tag: 'zones' })
  f.table(ids.tzZones, 2, base.ZONES.flatMap((z) => [f.str(z[0]), f.str(z[1])]))
  f.table(ids.tzAliases, 2, base.ZONE_ALIASES.flatMap((a) => [f.str(a[0]), f.str(a[1])]))
  const words = (list) => list.flatMap((v) => [v & 0xffff, v >>> 16])
  const bytes = (list) => {
    const out = []
    for (let i = 0; i < list.length; i += 2) out.push(list[i] | ((list[i + 1] ?? 0) << 8))
    return out
  }
  f.table(ids.tzIndex, 2, words(tz.TZ_INDEX))
  f.table(ids.tzHistory, 1, bytes(tz.TZ_HISTORY))
  f.table(ids.tzTupleAt, 2, words(tz.TZ_TUPLE_AT))
  f.table(ids.tzTuples, 1, bytes(tz.TZ_TUPLES))
  // Each name's text, its word codes (below U+0020) spelled out.
  const raw = utf8(tz.TZ_STR_TEXT)
  const decoded = []
  for (let k = 0; k < tz.TZ_STR_LEN.length; k++) {
    const block = Math.floor(k / 32) * 32
    let start = tz.TZ_STR_AT[k / 32 | 0]
    for (let j = block; j < k; j++) start += tz.TZ_STR_LEN[j]
    const s = raw.toString('utf8', start, start + tz.TZ_STR_LEN[k])
    decoded.push([...s].map((c) => (c.codePointAt(0) < 32 && c.codePointAt(0) >= 1 ? tz.TZ_WORDS[c.codePointAt(0) - 1] : c)).join(''))
  }
  f.table(ids.tzNames, 1, decoded.map((s) => f.str(s)))
  f.table(ids.tzLocales, 1, tz.TZ_LOCALES.map((t) => f.str(t === 'zh-TW' ? 'zh-Hant' : t)))
  const n = (v) => [v & 0xffff, v >>> 16]
  f.table(ids.tzMeta, 5, [tz.TZ_MAX_TYPES, ...n(tz.TZ_HISTORY.length), ...n(tz.TZ_TUPLES.length)])
  const luni = (list) => list.flatMap((e) => [...n(e[0] >>> 0), e[1], e[2], e[3] & 0xffff])
  f.table(ids.chinese, 5, luni(cals.CHINESE))
  f.table(ids.dangi, 5, luni(cals.DANGI))
  const hijri = (list) => list.flatMap((e) => [e[0] & 0xffff, ...n(e[1] >>> 0), e[2]])
  f.table(ids.umalqura, 4, hijri(cals.HIJRI[0]))
  f.table(ids.islamic, 4, hijri(cals.HIJRI[1]))
  const out = f.encode()
  fs.writeFileSync(new URL('zones.zint', dir), out)
  written.zones = out.length
}
process.stdout.write(Object.entries(written).map(([t, n]) => t + ' ' + n).join('\n') + '\n')
