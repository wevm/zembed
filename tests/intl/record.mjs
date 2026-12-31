// Records tests/intl/parity.jsonl: each case's source and the SHA-256 of the text Node prints for
// it. `repo run test:intl-parity` runs every case on the Intl image and compares hashes, so Node,
// never Zembed, sets each expected value.
//
//   node tests/intl/record.mjs DJS/scripts/intl-num/intl-number.jsonl DJS/scripts/intl-loc/intl-locale.jsonl \
//     DJS/scripts/intl-dtf/intl-dtf.jsonl
//
// The number, locale and date suites come from djs's scripts/intl-num, scripts/intl-loc and
// scripts/intl-dtf (nanocode 3696f9d0, MIT or Apache-2.0, Copyright Earendil Inc). Only the
// cases of the native formatter stay: numbers, plural rules, locales, canonicalization and
// dates. A case's `tryf` helper becomes a global, since a cell evaluates `(0, eval)` text in the
// global scope, where a script's `const` is not visible. The date suite's parts cases lack the
// semicolon before their final `text` call, which a statement needs, so it gains one. djs has no
// collation suite, so the Collator cases below are Zembed's own. Without arguments, the script
// keeps the recorded djs cases and records the Collator cases again.
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync } from 'node:fs'

const file = new URL('parity.jsonl', import.meta.url)
const skip = ['plural-list-relative', 'displaynames', 'segmenter', 'supported-values']
const out = [JSON.stringify({ node: process.version, icu: process.versions.icu, cldr: process.versions.cldr })]

function record(id, src) {
  const text = execFileSync(process.execPath, ['-e', `globalThis.text=v=>process.stdout.write(v);${src}`], { encoding: 'utf8', maxBuffer: 64 << 20 })
  const sha256 = createHash('sha256').update(text, 'utf8').digest('hex')
  out.push(JSON.stringify({ id, sha256, src }))
}

if (process.argv.length > 2) {
  for (const path of process.argv.slice(2)) {
    for (const line of readFileSync(path, 'utf8').split('\n')) {
      if (line === '') continue
      const c = JSON.parse(line)
      if (skip.some((s) => c.id.includes(s))) continue
      record(c.id, c.src.replace('const tryf=', 'globalThis.tryf=').replace(')text(out.join', ');text(out.join'))
    }
  }
} else {
  for (const line of readFileSync(file, 'utf8').split('\n').slice(1)) {
    if (line !== '' && !JSON.parse(line).id.startsWith('intl-collator-')) out.push(line)
  }
}

// Words that cover the root order, expansions, contractions, case, accents, digits, punctuation,
// scripts, Han, kana and the tailored letters of each served language.
const words = ['a', 'A', 'b', 'B', 'ä', 'Ä', 'ae', 'af', 'ad', 'az', 'z', 'å', 'aa', 'Aa', 'AA', 'ö', 'ø',
  'o', 'oe', 'ü', 'ue', 'y', 'x', 'ch', 'Ch', 'CH', 'cz', 'h', 'i', 'I', 'ı', 'İ', 'ç', 'c', 'ğ', 'g', 'ş',
  's', 'ñ', 'n', 'nz', 'll', 'lz', 'l', 'č', 'ř', 'r', 'š', 'ž', 'cs', 'ccs', 'dzs', 'dz', 'gy', 'ggy',
  'ny', 'sz', 'ssz', 'zs', 'ő', 'ű', 'ă', 'â', 'î', 'ș', 'ţ', 'ț', 't', 'đ', 'd', 'ê', 'ô', 'ơ', 'ư', 'u',
  'e', 'ắ', 'ế', 'ng', 'ą', 'ć', 'ę', 'ł', 'ń', 'ó', 'ś', 'ź', 'ż', 'a b', 'a-b', 'ab', 'a,b', 'a1', 'a2',
  'a10', 'a01', 'a100', '1', '2', '10', '٣', '١٠', 'ā', 'á', 'ǎ', 'à', 'ê̄', 'ü̈', 'mā', 'а', 'б', 'ё',
  'е', 'α', 'β', 'ά', 'א', 'ב', 'ب', 'ت', 'ก', 'ข', 'เก', '가', '나', '각', 'ア', 'あ', 'イ', 'ぁ', 'ガ',
  '一', '丁', '中', '国', '日', '本', '伽', '佳', '可', '漢', '字', '貓', '猫', '丂', '乙', 'résumé',
  'resume', 'Resume', 'RESUME', 'cote', 'côte', 'coté', 'côté', 'Æ', 'æ', 'Ø', 'Å', 'ß', 'ss', 'ﬀ',
  'ff', '½', 'Ⅳ', 'ǅ', 'Dž', 'dž', '\u00a0', ' ', '_', '.', '!', '@', 'ｶ', 'カ', 'ｱ', 'eﬁ', '😀', '𠀀', '']
const options = [{}, { sensitivity: 'base' }, { sensitivity: 'accent' }, { sensitivity: 'case' },
  { sensitivity: 'variant' }, { numeric: true }, { ignorePunctuation: true }, { caseFirst: 'upper' },
  { caseFirst: 'lower' }, { usage: 'search' }, { usage: 'search', sensitivity: 'base' }]
const locales = ['en', 'en-US', 'de', 'de-AT', 'de-u-co-phonebk', 'de-DE-u-co-phonebk', 'sv', 'fi', 'da',
  'nb', 'no', 'nn', 'es', 'es-u-co-trad', 'tr', 'cs', 'pl', 'hu', 'ro', 'vi', 'fil', 'ru', 'uk', 'el',
  'he', 'ar', 'th', 'zh', 'zh-Hant', 'zh-TW', 'zh-u-co-zhuyin', 'zh-u-co-stroke', 'ja', 'ko', 'fr',
  'fr-CA', 'ca', 'it', 'nl', 'pt', 'id', 'sw', 'en-u-kn', 'en-u-kf-upper', 'da-u-kf-false',
  'sv-u-co-search', 'und', 'xx', 'hi']
const show = 'JSON.stringify(c.resolvedOptions())'
const sorted = 'W.slice().sort(c.compare).map(w=>JSON.stringify(w)).join(" ")'
const signs = 'S.map(x=>S.map(y=>"-=+"[c.compare(x,y)+1]).join("")).join("/")'
const pick = words.filter((w, i) => i % 5 === 0)
for (const locale of locales) {
  const src = `const W=${JSON.stringify(words)};const S=${JSON.stringify(pick)};const out=[];` +
    `for(const o of ${JSON.stringify(options)}){const c=new Intl.Collator(${JSON.stringify(locale)},o);` +
    `out.push(JSON.stringify(o)+" "+${show}+"\\n"+${sorted}+"\\n"+${signs})}text(out.join("\\n"))`
  record(`intl-collator-${locale.toLowerCase()}`, src)
}

// Options, keywords and the resolved locale, without any comparison.
const resolved = (tags) => `const out=[];for(const t of ${JSON.stringify(tags)})for(const o of [{},` +
  `{usage:'search'},{collation:'phonebk'},{collation:'trad'},{collation:'stroke'},` +
  `{numeric:false,caseFirst:'false'},{numeric:true,caseFirst:'upper'}]){out.push(t+" "+` +
  `JSON.stringify(o)+" "+JSON.stringify(new Intl.Collator(t,o).resolvedOptions()))}text(out.join("\\n"))`
record('intl-collator-resolved', resolved(['de-u-co-phonebk', 'de-u-co-phonebk-kn',
  'de-u-kn-false-co-phonebk', 'de-u-co-standard', 'de-u-co-search', 'de-u-co-invalid',
  'de-u-kf-upper-kn-true', 'de-u-kf-lower', 'de-u-kf-false', 'de-u-kf-bogus', 'de-u-kn-bogus',
  'es-u-co-trad', 'zh-u-co-pinyin', 'zh-u-co-stroke', 'zh-u-co-zhuyin', 'zh-u-co-unihan', 'zh-Hant-TW',
  'zh-HK', 'zh-Hans-HK', 'zh-SG', 'ja-u-co-unihan', 'de-CH', 'nb-NO', 'no', 'pt-BR', 'he-IL', 'iw',
  'ar-SA', 'in', 'tl', 'de-u-co-emoji', 'en-u-co-eor', 'ja-u-co-emoji', 'de-x-u-co-phonebk',
  'de-u-co-phonebk-x-u-co-trad']))
// Collations and keywords ICU offers beyond djs's tables, which the port departs on.
record('intl-collator-unserved', resolved(['ko-u-co-searchjl',
  'sv-u-co-reformed', 'en-US-u-va-posix', 'sr', 'fa']))

// Errors, option reads, the compare getter, supportedLocalesOf and localeCompare.
const surface = `const r=f=>{try{return JSON.stringify(f())}catch(e){return e.name}};const out=[];` +
  `const reads=[];const o=new Proxy({},{get(t,k){reads.push(String(k))}});new Intl.Collator('en',o);` +
  `out.push(reads.join());` +
  `for(const o of [{usage:'x'},{sensitivity:'x'},{caseFirst:'x'},{localeMatcher:'x'},{collation:'a'},` +
  `{collation:'phonebk-x'},{numeric:'yes'},{ignorePunctuation:0}])out.push(r(()=>new Intl.Collator('de',o).resolvedOptions()));` +
  `out.push(r(()=>new Intl.Collator('en',null)),r(()=>new Intl.Collator('x-y')),r(()=>Intl.Collator.call({})));` +
  `const c=new Intl.Collator('de');const f=c.compare;out.push(f===c.compare,f.name===''||f.name,f.length,` +
  `'prototype' in f,f('a','b'),f(),f(undefined,'v'),f(null,'nulm'));` +
  `out.push(r(()=>Object.getOwnPropertyDescriptor(Intl.Collator.prototype,'compare').get.call({})));` +
  `out.push(Intl.Collator.length,Intl.Collator.name,Object.prototype.toString.call(c));` +
  `out.push(JSON.stringify(Intl.Collator.supportedLocalesOf(['de-DE','ja','xx','zh-Hant-TW','en-u-co-phonebk'])));` +
  `out.push(r(()=>Intl.Collator.supportedLocalesOf('de',{localeMatcher:'x'})));` +
  `out.push('ä'.localeCompare('ad'),'ä'.localeCompare('ad','de-u-co-phonebk'),'a'.localeCompare('A'),` +
  `'a'.localeCompare('á',undefined,{sensitivity:'base'}),'a2'.localeCompare('a10','en',{numeric:true}),` +
  `'Z'.localeCompare('a','sv'),'ch'.localeCompare('h','cs'),'\\u0041\\u030a'.localeCompare('\\u00c5'),` +
  `r(()=>'a'.localeCompare('b','x-y')),r(()=>'a'.localeCompare('b','en',{usage:'x'})),` +
  `r(()=>String.prototype.localeCompare.call(null,'a')),String.prototype.localeCompare.length);` +
  `out.push(new Intl.Collator('en',{usage:'search'}).compare('a','A'),` +
  `new Intl.Collator('de-u-co-phonebk',{usage:'search'}).compare('ä','ae'),` +
  `new Intl.Collator('de-u-co-phonebk').compare('ä','ae'));text(out.join("\\n"))`
record('intl-collator-surface', surface)

// The Japanese prolonged sound mark, the emoji order and l·l under Catalan search, which the port
// departs on.
record('intl-collator-ja-prolonged', `text([new Intl.Collator('ja',{sensitivity:'base'}).compare('カー','かあ'),` +
  `new Intl.Collator('ja',{caseFirst:'upper'}).compare('カー','かあ')].join())`)
record('intl-collator-emoji', `text(['😀','🙂','😂','🐶','🐱','🍎','🚗','❤️','👍','🎉','⚽','a','1','!','©','™','←','☃']` +
  `.sort(new Intl.Collator('en-u-co-emoji').compare).join(' '))`)
record('intl-collator-ca-search', `text(new Intl.Collator('ca',{usage:'search'}).compare('l·l','lz')+'')`)

writeFileSync(file, out.join('\n') + '\n')
