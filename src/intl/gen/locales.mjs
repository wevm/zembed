// Writes src/intl/data/locale.zint: Intl.Locale's and canonicalization's tables.
//   node src/intl/gen/locales.mjs CLDR
// CLDR holds cldr-json 48.0.0's cldr-core supplemental likelySubtags.json, aliases.json,
// territoryInfo.json and availableLocales.json, and cldr-bcp47's bcp47/*.json. CLDR gives the
// keys; every value is Node's. Each table is one string of "key value" lines sorted by key,
// which src/intl/locale.zig binary searches in place.
// Ported from djs's scripts/intl-loc/gen.js (nanocode 3696f9d0, MIT or Apache-2.0,
// Copyright Earendil Inc).
import * as fs from 'node:fs'
import * as path from 'node:path'
import * as zint from './zint.mjs'

const dir = process.argv[2]
const read = (f) => JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8'))
// The order is the table id, which src/intl/locale.zig names.
const names = ['LIKELY', 'MIN_KEEP', 'LANG_ALIAS', 'REGION_ALIAS', 'SCRIPT_ALIAS', 'VARIANT_ALIAS',
  'EXT_ALIAS', 'REGION_HC', 'REGION_CA', 'REGION_WK', 'REGION_TZ', 'LOCALE_HC', 'LOCALE_CA',
  'LOCALE_WK', 'LOCALE_NU', 'LOCALE_CO', 'RTL_SCRIPTS', 'PLURALS', 'PLURAL_RANGES']
const tables = {}
const table = (name, rows) => {
  const sorted = [...new Map(rows).entries()].sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0))
  tables[name] = sorted.map(([k, v]) => k + ' ' + v + '\n').join('')
}

const likelyKeys = Object.keys(read('likelySubtags.json').supplemental.likelySubtags)
const likely = []
for (const k of likelyKeys) {
  let v
  try { v = new Intl.Locale(k).maximize().toString() } catch { continue }
  const lang = k.split('-')[0]
  // "~" stands for the key's own language.
  likely.push([k, v.startsWith(lang + '-') && lang !== 'und' ? '~' + v.slice(lang.length) : v])
}
const keep = []
for (const k of likelyKeys.filter((k) => k.startsWith('und-'))) {
  const l = new Intl.Locale(k)
  if (l.minimize().toString() === k) keep.push(['und-' + (l.script || '') + '-' + (l.region || ''), '1'])
}
table('MIN_KEEP', keep)
table('LIKELY', likely)

const alias = read('aliases.json').supplemental.metadata.alias
const dash = (s) => s.replace(/_/g, '-')
const canon = (t) => { try { return Intl.getCanonicalLocales(t)[0] } catch { return null } }
const langRows = []
for (const k of Object.keys(alias.languageAlias)) {
  const key = dash(k).toLowerCase()
  const c = canon(key)
  if (c && c.toLowerCase() !== key) langRows.push([key, c])
}
table('LANG_ALIAS', langRows)
const regionRows = []
for (const [k, v] of Object.entries(alias.territoryAlias)) {
  const c = canon('und-' + k)
  if (!c || c === 'und-' + k) continue
  const def = new Intl.Locale(c).region
  const opts = v._replacement.split(' ')
  regionRows.push([k, [def, ...opts.filter((o) => o !== def)].join(' ')])
}
table('REGION_ALIAS', regionRows)
const sub = (keys, pick) => keys.map((k) => {
  const c = canon('und-' + k)
  return c && c !== 'und-' + k ? [k, pick(c)] : null
}).filter(Boolean)
table('SCRIPT_ALIAS', sub(Object.keys(alias.scriptAlias), (c) => new Intl.Locale(c).script))
table('VARIANT_ALIAS', sub(Object.keys(alias.variantAlias), (c) => c.slice(4)))

const ext = []
const valid = (t) => /^[a-z0-9]{3,8}(-[a-z0-9]{3,8})*$/.test(t)
for (const f of fs.readdirSync(path.join(dir, 'bcp47')).filter((f) => f.endsWith('.json'))) {
  const kw = read(path.join('bcp47', f)).keyword
  for (const e of ['u', 't']) {
    if (!kw || !kw[e]) continue
    for (const [key, types] of Object.entries(kw[e])) {
      for (const [type, info] of Object.entries(types)) {
        if (type.startsWith('_')) continue
        // ICU 78 also turns "yes" into "true" for keys whose true type has no "yes" alias (ka, kf,
        // kr, ks, kv). ECMA-402 and Test262 keep those, so only CLDR's aliases are probed.
        const cands = [type, ...String(info._alias || '').split(' ').filter(Boolean), 'true']
        if (info._preferred) cands.push(info._preferred)
        for (const t of cands) {
          const lt = t.toLowerCase()
          if (!valid(lt)) continue
          const tag = 'und-' + e + '-' + key + '-' + lt
          let c
          try { c = Intl.getCanonicalLocales(tag)[0] } catch { continue }
          if (c !== tag) ext.push([e + '-' + key + '-' + lt, c.slice(('und-' + e + '-' + key).length + 1) || '-'])
        }
      }
    }
  }
}
for (const k of Object.keys(alias.subdivisionAlias)) for (const key of ['rg', 'sd']) {
  const tag = 'und-u-' + key + '-' + k.toLowerCase()
  const c = canon(tag)
  if (c && c !== tag) ext.push(['u-' + key + '-' + k.toLowerCase(), c.slice(tag.length - k.length)])
}
table('EXT_ALIAS', ext)

const info = (t) => {
  const l = new Intl.Locale(t)
  const w = l.getWeekInfo()
  return {
    hc: l.getHourCycles().join(','), ca: l.getCalendars().join(','),
    wk: w.firstDay + ':' + w.weekend.join(',') + ':' + w.minimalDays,
    nu: l.getNumberingSystems().join(','), co: l.getCollations().join(','),
    tz: l.getTimeZones() ? l.getTimeZones().join(',') : '', dir: l.getTextInfo().direction,
  }
}
const territories = Object.keys(read('territoryInfo.json').supplemental.territoryInfo)
const regions = new Set([...territories,
  ...likelyKeys.filter((k) => /^und-([A-Z]{2}|\d{3})$/.test(k)).map((k) => k.slice(4)),
  '001', '150', '419', 'EU', 'EZ', 'UN', 'QO'])
for (const r of Object.keys(alias.territoryAlias)) regions.delete(r)
const byRegion = {}
for (const r of regions) { try { byRegion[r] = info('zxx-' + r) } catch {} }
const def = info('zxx')
for (const f of ['hc', 'ca', 'wk', 'tz']) {
  const rows = []
  for (const [r, v] of Object.entries(byRegion)) if (v[f] !== def[f] || f === 'tz') rows.push([r, v[f]])
  table('REGION_' + f.toUpperCase(), rows)
}
const available = [...new Set(Intl.DateTimeFormat.supportedLocalesOf(
  read('availableLocales.json').availableLocales.full.map((x) => canon(x) || 'und')))]
const maxKey = (t) => { const m = new Intl.Locale(t).maximize(); return m.language + '-' + m.script + '-' + m.region }
const own = (t) => {
  const l = new Intl.Locale(t)
  if (l.language === 'und' || !l.language) return []
  const parts = [[l.language, l.script, l.region], [l.language, l.script], [l.language, l.region], [l.language]]
  return [...new Set(parts.map((p) => p.filter(Boolean).join('-')))]
}
const overrides = { hc: new Map(), ca: new Map(), wk: new Map() }
const local = { nu: new Map(), co: new Map() }
const regionOf = (t) => new Intl.Locale(t).region || new Intl.Locale(t).maximize().region
const predictRegion = (f, t) => {
  const k = maxKey(t)
  if (overrides[f].has(k)) return overrides[f].get(k)
  const r = regionOf(t)
  return byRegion[r] ? byRegion[r][f] : def[f]
}
const predictLocal = (f, t) => {
  for (const c of own(t)) if (local[f].has(c)) return local[f].get(c)
  return def[f]
}
available.sort((a, b) => a.split('-').length - b.split('-').length || (a < b ? -1 : 1))
const sampleRegions = ['US', 'GB', 'DE', 'FR', 'ES', 'MX', 'BR', 'PT', 'IT', 'NL', 'BE', 'CH', 'AT',
  'JP', 'CN', 'TW', 'HK', 'KR', 'RU', 'IN', 'EG', 'SA', 'AE', 'IR', 'IL', 'CA', 'AU', 'ZA', 'NG',
  '419', '001', '150']
const sample = [...available]
for (const t of available) {
  const l = new Intl.Locale(t)
  if (!l.region && !l.script) for (const r of sampleRegions) sample.push(t + '-' + r)
}
for (const r of sampleRegions) sample.push('und-' + r)
for (const t of sample) {
  let v
  try { v = info(t) } catch { continue }
  for (const f of ['hc', 'ca', 'wk']) if (predictRegion(f, t) !== v[f]) overrides[f].set(maxKey(t), v[f])
  for (const f of ['nu', 'co']) if (predictLocal(f, t) !== v[f] && own(t).length) local[f].set(own(t)[0], v[f])
}
for (const f of ['hc', 'ca', 'wk']) table('LOCALE_' + f.toUpperCase(), [...overrides[f]])
for (const f of ['nu', 'co']) table('LOCALE_' + f.toUpperCase(), [...local[f]])
const scripts = likelyKeys.filter((k) => /^und-[A-Z][a-z]{3}$/.test(k)).map((k) => k.slice(4))
const rtl = scripts.filter((s) => { try { return info('zxx-' + s).dir === 'rtl' } catch { return false } })
tables.RTL_SCRIPTS = rtl.sort().join(',')

// Plural rules for every CLDR language: "lang-c" (cardinal) or "lang-o" (ordinal) to its rules
// in CLDR's order, "category:condition" joined by ";" without samples (other holds otherwise).
// Ranges: "lang" to its "start-end:result" pairs joined by ";". A pair it lacks is other.
const order = ['zero', 'one', 'two', 'few', 'many', 'other']
const plural = []
for (const [file, suffix, type] of [['plurals.json', 'c', 'cardinal'], ['ordinals.json', 'o', 'ordinal']]) {
  const rules = read(file).supplemental['plurals-type-' + type]
  for (const [lang, row] of Object.entries(rules)) {
    if (lang === 'root') continue
    const cats = Object.keys(row).map((k) => k.split('-').pop())
    const text = order.filter((c) => c !== 'other' && cats.includes(c))
      .map((c) => c + ':' + row['pluralRule-count-' + c].split('@')[0].trim()).join(';')
    plural.push([lang + '-' + suffix, text || '-'])
  }
}
table('PLURALS', plural)
const ranges = []
for (const [lang, row] of Object.entries(read('pluralRanges.json').supplemental.plurals)) {
  const pairs = []
  for (const [k, v] of Object.entries(row)) {
    const [, , a, , b] = k.split('-')
    pairs.push(a + '-' + b + ':' + v)
  }
  ranges.push([lang, pairs.join(';') || '-'])
}
table('PLURAL_RANGES', ranges)

const file = zint.create({ kind: 0, icu: process.versions.icu, cldr: process.versions.cldr, tag: 'locale' })
names.forEach((name, id) => {
  if (tables[name] === undefined) throw Error('no table ' + name)
  file.table(id, 1, [file.str(tables[name])])
})
const out = new URL('../data/locale.zint', import.meta.url)
fs.writeFileSync(out, file.encode())
process.stderr.write('locale.zint ' + fs.statSync(out).size + ' bytes from node ' + process.version + '\n')
