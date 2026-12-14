import {readFile} from 'node:fs/promises'
import {build} from 'esbuild'

let source = await readFile('node_modules/@formatjs/intl-collator/polyfill-force.js','utf8')
const tables = {}
source = source.replace(/^const (rootTrie|rootElements|hanRanks) = JSON.parse\((.*)\);/gm,
  (_, name, text) => {
    tables[name] = JSON.parse(JSON.parse(text))
    return ''
  })
// Page by first code point. Keep contractions in the original trie format.
const pages = {}
for (const [point, node] of Object.entries(tables.rootTrie.next)) {
  const page = pages[point >>> 7] ??= []
  page[point & 127] = node.next ? node : node.value
}
function chunks(values) {
  const result = []
  for(let i=0; i<values.length; i+=128) result.push(values.slice(i,i+128))
  return result
}
function paged(name, data) {
  const page = Object.fromEntries(Object.entries(data).map(([k,v])=>[k,JSON.stringify(v)]))
  return `const ${name} = pageReader(${JSON.stringify(page)});\n`
}
const prelude = `function pageReader(pages) {
  return function(index) {
    const key = index >>> 7;
    let values = pages[key];
    if (typeof values === 'string') pages[key] = values = parseJSON(values);
    return values && values[index & 127];
  };
}\n` + paged('rootNode',pages) + paged('element',chunks(tables.rootElements)) + paged('hanRank',chunks(tables.hanRanks))
source = source.replace('let node = rootTrie;', 'let node;')
  .replace('const next = ownValue(node, "next");','const next = node && ownValue(node, "next");')
  .replace('node = next && ownValue(next, codePoints[i]);', `node = i === start ? rootNode(codePoints[i]) : next && ownValue(next, codePoints[i]);
    if (typeof node === 'number') { matchedElements = element(node); matchedLength = 1; break; }`)
  .replace('rootElements[value]', 'element(value)')
  .replace('hanRanks[range[2] + codePoint - start]', 'hanRank(range[2] + codePoint - start)')
const start = source.indexOf('const collationTailorings = ')
const end = source.indexOf(';\n// packages',start)
const locales = JSON.parse(source.slice(start+'const collationTailorings = '.length,end).replaceAll('\\x','\\u00'))
const levels = ['primary','secondary','tertiary','identical','quaternary']
for (const locale of Object.values(locales)) {
  for (const [name, data] of Object.entries(locale)) {
    data.rules = data.rules.map(rule=>rule[0]==='relation' && rule.length===3 ? levels.indexOf(rule[1])+rule[2] : rule)
    locale[name] = JSON.stringify(data)
  }
}
source = source.slice(0,start) + prelude + `const levels=${JSON.stringify(levels)}, collationTailorings=${JSON.stringify(locales)}` + source.slice(end)
source = source.replace('return data && ownValue(data, collation);', `let entry = data && ownValue(data, collation);
  if(typeof entry==='string') {
    entry = parseJSON(entry);
    for(let i=0;i<entry.rules.length;i++) {
      const rule = entry.rules[i];
      if(typeof rule==='string') entry.rules[i]=['relation',levels[rule[0]],apply(stringSlice,rule,[1])];
    }
    data[collation] = entry;
  }
  return entry;`)
source += `
Object.defineProperty(Intl.Collator, 'name', {value: 'Collator', configurable: true});
const IntrinsicCollator = Intl.Collator, toText = String, applyCompare = Reflect.apply;
const compareGetter = Object.getOwnPropertyDescriptor(IntrinsicCollator.prototype, 'compare').get;
Object.assign(String.prototype, {
  localeCompare(other) {
    if (this == null || typeof this === 'symbol') throw new TypeError('Expected a string');
    const left = toText(this);
    if (typeof other === 'symbol') throw new TypeError('Expected a string');
    const right = toText(other);
    const collator = new IntrinsicCollator(arguments[1], arguments[2]);
    return applyCompare(compareGetter, collator, [])(left, right);
  }
});`
await build({banner:{js:'// Realm initializer.'},stdin:{contents:source,resolveDir:process.cwd()},bundle:true,minify:true,format:'iife',target:'es2022',charset:'utf8',outfile:'collator.js'})
