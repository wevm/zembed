import { build } from 'esbuild'
import { existsSync } from 'node:fs'
import { mkdir, readFile } from 'node:fs/promises'

const imports = []
// The image formats English. Each locale in `extra` is a setup script in `locales/`, which an
// image runs after the Intl scripts. Add a locale to `extra` to write its script.
const locales = []
const extra = 'ar ar-EG de de-AT en-GB en-IN es fa fr hi it ja ko pl pt pt-PT ru sl sv th tr zh zh-Hant'.split(' ')
const calendars = []
const calendarPackages = []
for (const name of Object.keys(JSON.parse(await readFile('package.json', 'utf8')).dependencies)) {
  if (!name.startsWith('@formatjs/intl-datetimeformat-calendar-')) continue
  calendarPackages.push(name)
  calendars.push(`import './node_modules/${name}/index.js'`)
  calendars.push(`import './node_modules/${name}/locale-data/en.js'`)
}
imports.push(`import './node_modules/@formatjs/intl-pluralrules/locale-data/gv.js'`)
for (const locale of locales) {
  if (locale.includes('-')) continue
  imports.push(`import './node_modules/@formatjs/intl-pluralrules/locale-data/${locale}.js'`)
}
// The date parser expands thousands of patterns. Only expand locales the cell uses.
const packs = { DateTimeFormat: {}, NumberFormat: {}, RelativeTimeFormat: {}, ListFormat: {} }
const dateSource = await readFile('node_modules/@formatjs/intl-datetimeformat/polyfill-force.js', 'utf8')
const aliases = JSON.parse(dateSource.match(/const defaultContent = (\{[^;]+\});/)[1])
// Share repeated skeletons, patterns and zone names across locale packs. Keep the
// dictionary flat so an idle cell does not allocate a JS object for each string.
const tokens = new Map()
let dictionary = '', offsets = ''
function offset() {
  return String.fromCharCode(256 + (dictionary.length >>> 12), 256 + (dictionary.length & 4095))
}
function pack(raw, locale) {
  const parts = raw.match(/(?:"(?:[^"\\]|\\.)*"|[^"\\])[^"\\]*/gu)
  if (parts.join('') !== raw) throw Error(locale)
  return parts.map(part => {
    if (!tokens.has(part)) {
      const code = tokens.size + 256
      if (code >= 0x10000 - 2048) throw Error('Date dictionary overflow')
      tokens.set(part, String.fromCharCode(code < 0xd800 ? code : code + 2048))
      offsets += offset()
      dictionary += part
    }
    return tokens.get(part)
  }).join('')
}
for (const [name, data] of Object.entries(packs)) {
  for (const locale of locales) {
    const path = `node_modules/@formatjs/intl-${name.toLowerCase()}/locale-data/${locale}.js`
    const text = await readFile(path, 'utf8')
    const raw = name === 'DateTimeFormat' ? JSON.parse(text.match(/JSON\.parse\((.*)\)\);/)[1])
      : JSON.stringify(JSON.parse(text.slice(text.indexOf('})(') + 3, text.lastIndexOf(');'))))
    data[locale] = name === 'DateTimeFormat' ? pack(raw, locale) : raw
  }
}
offsets += offset()
const groups = [[], []]
const data = await readFile('combining.txt','utf8')
for (const [,lo,hi,value] of data.matchAll(/^([0-9A-F]+)(?:\.\.([0-9A-F]+))?\s*; (\d+)/gm)) {
  if (+value) groups[+(value === '230')].push(`\\u{${lo}}` + (hi ? `-\\u{${hi}}` : ''))
}
const main = (await readFile('main.mjs','utf8')).replace('// Calendar data.', calendars.join('\n'))
// The bundled CLDR tables predate the North American links in tzdata 2026f.
const links = {
  CST6CDT: 'America/Chicago', EST: 'America/Panama', EST5EDT: 'America/New_York',
  HST: 'Pacific/Honolulu', MST: 'America/Phoenix', MST7MDT: 'America/Denver',
  PST8PDT: 'America/Los_Angeles',
}
const fixedZones = Array.from({length: 27}, (_, i) => i - 14).filter(Boolean)
  .map(i => `Etc/GMT${i > 0 ? '+' : ''}${i}`).sort()
const entry = [main, ...imports,
  `const dictionary = ${JSON.stringify(dictionary)}, offsets = ${JSON.stringify(offsets)};`,
  `const packs = ${JSON.stringify(packs)};`,
  `const aliases = ${JSON.stringify(aliases)};`,
  await readFile('locales.mjs','utf8'),
  `const intervening = /[${groups[0].join('')}]/u, above = /[${groups[1].join('')}]/u;`,
  await readFile('casing.mjs','utf8')].join('\n')
await build({
  banner: { js: '// Realm initializer.' },
  stdin: { contents: entry, resolveDir: process.cwd() },
  bundle: true, minify: true, format: 'iife', charset:'utf8', target: 'es2022', outfile: 'runtime.js',
  plugins: [{ name: 'cell', setup(b) {
    // Use ordinary spaces between English clock fields and day periods.
    b.onLoad({filter: /intl-datetimeformat\/locale-data\/en.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8')).replaceAll('\\u202F', ' '),
    }))
    b.onLoad({filter: /temporal\/native.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8')).replace('let metadata;',
        `Object.assign(links_default, ${JSON.stringify(links)});
         Object.assign(primary_default, ${JSON.stringify(links)}); let metadata;`),
    }))
    // Sequential queries reuse the last boundary, never the caller's mutable result.
    b.onLoad({filter: /intl-segmenter\/polyfill-force.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8'))
        .replace('writeSegments(this, {', 'writeSegments(this, { start: 0, end: 0,')
        .replace('const { model, input } = requireState(readSegments, this);',
          `const state = requireState(readSegments, this), {model, input} = state;`)
        .replace('let previousBreakPoint = 0;',
          `if (position >= state.start && position < state.end)
             return createSegmentDataObject(model, substring(input,state.start,state.end), state.start, input);
           let previousBreakPoint = 0;`)
        .replace('const segment = substring(checkString, 0, cursor);',
          `state.start = previousBreakPoint; state.end = previousBreakPoint + cursor;
           const segment = substring(checkString, 0, cursor);`),
    }))
    // ECMA-402 uses the requested minimum digits, not the source string's precision.
    b.onLoad({filter: /intl-numberformat\/polyfill-force.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8')).replace(
        'if (intlObject.trailingZeroDisplay === "stripToMinimum") {', '{'),
    }))
    b.onLoad({filter: /intl-supportedvaluesof\/polyfill-force.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8')).replace('"Europe/Amsterdam",',
        `${JSON.stringify(fixedZones).slice(1,-1)},"Europe/Amsterdam",`),
    }))
    b.onLoad({filter: /intl-datetimeformat\/polyfill-force.js$/}, async ({path}) => ({
      contents: (await readFile(path, 'utf8')).replace(
        'function matchComponents(options, formats, data, matcher) {',
        `let previousMatch;
         function matchComponents(options, formats, data, matcher) {
           const prev = previousMatch;
           if (prev && prev.data === data && prev.formats === formats && prev.matcher === matcher) {
             let same = true;
             for (const key in options) if (options[key] !== prev.options[key]) same = false;
             for (const key in prev.options) if (options[key] !== prev.options[key]) same = false;
             if (same) return prev.result;
           }
           const result = selectComponents(options, formats, data, matcher);
           previousMatch = { options, formats, data, matcher, result };
           return result;
         }
         function selectComponents(options, formats, data, matcher) {`).replace(
        'const parts = packedZones[index].split("|"), zone = parts[0];',
        `const packed = packedZones[index], zone = packed.slice(0,packed.indexOf('|'));
         Object.defineProperty(zones,zone,{enumerable:true,configurable:true,get(){
         const parts = packed.split('|');`)
        .replace('zones[zone] = rows;', 'Object.defineProperty(zones,zone,{value:rows});')
        .replace('zones[zone].future = data.future[zone];', 'rows.future = data.future[zone]; return rows; }});')
        .replace('const UPPERCASED_LINKS =', `Object.assign(links_default, ${JSON.stringify(links)});
          Object.assign(primary_default, ${JSON.stringify(links)}); const UPPERCASED_LINKS =`)
        .replace('DateTimeFormat.tzData = addFixedTimeZones(UnpackTimeZoneData(d));',
          `DateTimeFormat.tzData = addFixedTimeZones(UnpackTimeZoneData(d));
           for (const zone of objectKeys(DateTimeFormat.tzData)) {
             const id = zone.toUpperCase();
             if (!HasOwnProperty(UPPERCASED_LINKS,id)) UPPERCASED_LINKS[id] = zone;
           }`)
        .replace('const absoluteSeconds = mathAbs(mathTrunc(offsetInMs / 1e3));',
          `if (!offsetInMs) return insertLocaleValue(gmtFormat, '');
           const absoluteSeconds = mathAbs(mathTrunc(offsetInMs / 1e3));`)
    }))
  }}]
})
// Each locale script registers FormatJS's locale data through `__addLocaleData`, which the
// image keeps. The calendars' Chinese names travel with `zh`.
await mkdir('locales', { recursive: true })
for (const locale of extra) {
  const plural = existsSync(`node_modules/@formatjs/intl-pluralrules/locale-data/${locale}.js`)
    ? locale : locale.split('-')[0]
  const files = [`@formatjs/intl-pluralrules/locale-data/${plural}`]
  for (const name of ['numberformat', 'datetimeformat', 'relativetimeformat', 'listformat']) {
    files.push(`@formatjs/intl-${name}/locale-data/${locale}`)
  }
  if (locale === 'zh') files.push(...calendarPackages.map(name => `${name}/locale-data/zh`))
  await build({
    banner: { js: `// Intl locale ${locale}. Run it after runtime.js and collator.js.` },
    // Parse the date patterns while recording the image, as warm.js does for English.
    stdin: { contents: [...files.map(file => `import './node_modules/${file}.js'`),
      `new Intl.DateTimeFormat('${locale}', { timeZone: 'UTC' }).format(0)`].join('\n'), resolveDir: process.cwd() },
    bundle: true, minify: true, format: 'iife', charset: 'utf8', target: 'es2022', outfile: `locales/${locale}.js`,
  })
}
