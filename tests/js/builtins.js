const p = (...xs) => text(xs.map((x) => { try { return typeof x === 'string' ? x : JSON.stringify(x) ?? String(x) } catch { return String(x) } }).join(' | '))
//@ eval-completions
p(eval('1; {}'), eval('1; if (false) 2'), eval('1; for (;;) break'))
p(eval('1; switch (2) { case 3: 4 }'), eval('1; try { 2; throw 3 } catch {}'))
p(eval('try { 7 } finally { 8 }'), eval('done: try { 7 } finally { 9; break done }'))
//= 1 | undefined | undefined
//= undefined | undefined
//= 7 | 9
//@ eval-local
function inspect(x) {
  const y = 7
  const read = eval('x += y; () => x')
  x++
  try { eval('y = 0') } catch (e) { p(e.name) }
  p(read(), x, y, (0, eval)('typeof x'))
}
inspect(2)
//= TypeError
//= 10 | 10 | 7 | undefined
function outer(x) {
  const y = 9
  return () => () => eval('eval("x += y")')
}
const update = outer(1)()
p(update(), update())
//= 10 | 19
//@ tail-recursion
function even(n) { return n === 0 ? true : odd(n - 1) }
function odd(n) { return n === 0 ? false : even(n - 1) }
p(even(100001), odd(100001))
//= false | true
//@ catch-arguments
const original = Array.prototype.values
function f() {
  var x = 1
  let read
  try { throw 2 } catch (x) {
    read = () => x
    var x = 3
  }
  p(x, read(), arguments[Symbol.iterator] === original)
}
Array.prototype.values = Array.prototype[Symbol.iterator] = null
f()
//= 1 | 3 | true
//@ string-methods
const s = '  Hello, World  '
p(s.trim(), s.trimStart(), s.trimEnd(), s.padStart(20, '*'), 'ab'.padEnd(5, '12'), 'abc'.repeat(3))
p('a,b,,c'.split(','), 'abc'.split(''), 'a1b2c3'.split(/\d/), 'abc'.charAt(1), 'abc'.charCodeAt(1), 'abc'.codePointAt(0))
p('Hello'.startsWith('He'), 'Hello'.endsWith('lo'), 'Hello'.includes('ell'), 'hello'.lastIndexOf('l'), 'abc'.substring(2, 0), 'abcdef'.substr?.(1, 2))
p('x'.concat('y', 1, null), 'ABC'.toLowerCase(), 'a-b-c'.replaceAll('-', '+'), String.fromCharCode(72, 105), 'abc'.localeCompare('abd'))
//@ string-unicode
const e = 'héllo wörld 😀'
p(e.length, e.toUpperCase(), [...e].length, e.slice(-2), e.codePointAt(12), encodeURIComponent?.('a b&c'))
//@ array-methods
const a = [3, 1, 4, 1, 5, 9, 2, 6]
p(a.indexOf(1), a.lastIndexOf(1), a.includes(9), a.find((x) => x > 4), a.findIndex((x) => x > 4), a.findLast?.((x) => x < 3))
p(a.some((x) => x > 8), a.every((x) => x > 0), a.join('|'), a.slice(2, -2), [1, [2, [3, [4]]]].flat(2), a.flatMap((x) => [x, x]).length)
p([...a].reverse(), [...a].sort(), Array.from({ length: 3 }, (_, i) => i * i), Array.of(7, 8), Array.isArray(a), new Array(3).fill(0))
const b = [1, 2, 3, 4, 5]
p(b.splice(1, 2, 'x'), b, b.concat([6], 7), b.at(-1), b.entries().next().value, [...b.keys()])
//@ array-sort-stable
const people = [{ n: 'a', age: 30 }, { n: 'b', age: 25 }, { n: 'c', age: 30 }, { n: 'd', age: 25 }]
p(people.sort((x, y) => x.age - y.age).map((p) => p.n).join(''))
p(['b', 'a', 'C', 'B'].sort(), [10, 9, 1, 100].sort(), [3, undefined, 1].sort())
//@ array-sort-numeric
const rows = [9, 4, 8, 7, 2, 4, 5, 9, 11, 14, 13, 0, 3].map((v, i) => ({ v, i }))
const cmp = (a, b) => a.v % 4 - b.v % 4 || b.v - a.v
p(rows.toSorted(cmp).map(r => r.i))
// A late accessor ends the numeric merge. Its throw must leave the input intact.
Object.defineProperty(rows[10], 'v', { get() { throw 'read' } })
try { rows.sort(cmp) } catch (e) { p(e, rows.map(r => r.i)) }
//@ object-methods
const o = { b: 2, a: 1, 1: 'one', 0: 'zero' }
p(Object.keys(o), Object.values(o), JSON.stringify(Object.entries(o)), JSON.stringify(Object.fromEntries([['x', 1]])))
p(JSON.stringify(Object.assign({}, o, { c: 3 })), Object.freeze({ a: 1 }).a, Object.isFrozen(Object.freeze({})), o.hasOwnProperty('a'), Object.hasOwn?.(o, 'b'))
//@ math
p(Math.abs(-3), Math.floor(-1.5), Math.ceil(1.2), Math.round(2.5), Math.round(-2.5), Math.trunc(-4.7), Math.sign(-3))
p(Math.min(), Math.max(), Math.sqrt(2), Math.pow(2, 0.5), Math.hypot(3, 4), Math.log10(1000))
p(Math.PI, Math.E, Math.sin(0), Math.cos(Math.PI), Math.atan2(1, 1), Math.exp(1), Math.log(Math.E))
//@ number-methods
p(Number.isInteger(5.0), Number.isSafeInteger(2 ** 53), Number.isFinite('5'), isFinite('5'), Number.isNaN('x'), isNaN('x'))
p((1234.5678).toFixed(1), (0.000001234).toPrecision(2), (123456).toExponential(2), (-0).toString(), 1e-7, 123e20, 2 ** 64)
p(Number(''), Number(' 12 '), Number('1e3'), Number(null), Number([5]), Number('12px'), +true, Number.parseFloat('.5'))
//@ json-edge
p(JSON.stringify([undefined, () => 1, NaN, Infinity, null]), JSON.stringify({ a: undefined, b: () => 1 }), JSON.stringify('a"b\n\u0001'))
p(JSON.stringify(new Date(0)), JSON.stringify({ toJSON() { return 'X' } }), JSON.parse('[1,"2",{"a":null}]')[2].a, JSON.parse(' 1e2 '))
p(JSON.stringify({ a: [1, 2], b: { c: {} } }, null, '\t'), JSON.stringify([[]], null, 4), JSON.stringify({ a: 1, b: 2 }, ['b']))
//@ json-errors
for (const t of ['{', '[1,]', '{"a":1,}', 'tru', '"abc', '01', '1 2', '']) {
  try { JSON.parse(t) } catch (e) { p(t, e.message) }
}
//@ json-circular
const c = {}; c.self = c
try { JSON.stringify(c) } catch (e) { p(e.name, e.message) }
//@ map-set-ops
const m = new Map()
m.set('a', 1).set('b', 2).set(NaN, 'nan')
m.delete('a')
p(m.size, m.has('b'), m.get(NaN), [...m.entries()].join(';'), JSON.stringify([...m]))
const s = new Set('hello')
s.add('z'); s.delete('h')
p(s.size, [...s].join(''), s.has('l'))
m.forEach((v, k) => p(k, v))
//@ regexp-methods
const re = /(?<word>\w+)@(\w+)\.com/
const m = 'mail bob@example.com now'.match(re)
p(m.index, m[0], m.groups.word, m[2], m.length)
p([...'a1b22c333'.matchAll(/\d+/g)].map((x) => x[0]), 'aaa'.replace(/a/g, (x, i) => i), /x/i.flags, /a/gimsuy.flags, new RegExp('a+', 'g').source)
const g = /o/g
p(g.test('foo'), g.lastIndex, g.exec('foo')?.index, 'a.b*c'.replace(/[.*]/g, '\\$&'))
//@ regexp-first-char
const t = 'aab Bc 12.5x é_y'
const first = [/[^a]+/, /B/i, /\D+/, /\W/, /\S+$/, /x*y/, /(?<=a)b/, /é/, /[b-c]/y, /[^ab ]+/g]
p(first.map((r) => JSON.stringify(t.match(r))), 'éab'.search(/[^é]/), 'ÀB'.match(/b/i)?.index)
const keep = [/a+a/, /[a-c]+b/, /\d+\.\d/, /a*$/, /(a+)\1/, /\w+\s/, /a+A/i, /[^b]+b/, /a+(?=b)/, /a+b|a+c/]
p(keep.map((r) => JSON.stringify('xaaab aac 12.5 aaA'.match(r))), 'aaaa'.replace(/a+a/g, '-'))
//@ date-methods
const d = new Date(Date.UTC(2024, 0, 31, 13, 45, 30, 123))
p(d.getTime(), d.toISOString(), d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), d.getUTCHours(), JSON.stringify(d))
p(new Date('2024-02-29T12:00:00Z').getTime(), Date.parse('2024-01-01'), new Date(NaN).getTime(), String(new Date(NaN)))
//@ promise-combinators
const r1 = await Promise.allSettled([Promise.resolve(1), Promise.reject(new Error('x')), tools.echo(3)])
p(JSON.stringify(r1.map((r) => r.status)), r1[1].reason.message)
p(await Promise.race([tools.echo('a'), new Promise(() => {})]), await Promise.any([Promise.reject(1), tools.echo('b')]))
try { await Promise.any([Promise.reject(1)]) } catch (e) { p(e.constructor.name, e.errors) }
//@ promise-chains
const p = Promise.resolve(1).then((x) => x + 1).then((x) => { throw new Error('e' + x) }).catch((e) => e.message).finally(() => p('fin'))
p(await p)
const q = new Promise((resolve, reject) => { resolve(5); reject(6); resolve(7) })
p(await q)
//@ errors
const e1 = new TypeError('bad', { cause: 'c' })
p(e1 instanceof TypeError, e1 instanceof Error, e1.name, e1.message, String(e1), e1.cause, Object.prototype.toString.call(e1))
const e2 = new Error()
p(JSON.stringify(e2.message), String(new RangeError('r')), typeof e2.stack)
//@ globals
p(typeof globalThis, typeof structuredClone, typeof setTimeout, typeof console, typeof Symbol, typeof BigInt, typeof Proxy, typeof Reflect)
//@ math-ulp
p(JSON.stringify([2, 3, 5, 7, 10, 0.3, 1e10, 123.456, -8, 0, -0, Infinity].map(Math.cbrt)), Math.atan2(1, 3), Math.asin(0.3), Math.acos(-0.7))
//@ regexp-under-collection
const s = 'ab'.repeat(1000); const keep = []; let n = 0; for (let i = 0; i < 60; i++) { const m = s.match(/b/g); n += m.length; keep.push(m, s.replace(/a/g, 'x')); if (keep.length > 8) keep.splice(0, 2) } text(String(n))
//@ array-map-grows
const show = (v) => text(JSON.stringify(v)); const a = [1, 2]; show(a.map((x, i) => { if (i === 0) a.push(3); return x }))
//@ array-forEach-grows
const show = (v) => text(JSON.stringify(v)); const a = [1, 2]; const r = []; a.forEach((x, i) => { if (i === 0) a.push(3); r.push(x) }); show(r)
//@ array-filter-grows
const show = (v) => text(JSON.stringify(v)); const a = [1, 2]; show(a.filter((x, i) => { if (i === 0) a.push(3); return true }))
//@ array-forEach-shrinks
const show = (v) => text(JSON.stringify(v)); const a = [1, 2, 3]; const r = []; a.forEach((x, i) => { if (i === 0) a.pop(); r.push(x) }); show(r)
//@ descriptor-getter
const show = (v) => text(JSON.stringify(v)); const o = {}; Object.defineProperty(o, 'x', { get value() { return 7 } }); text(String(o.x))
//@ descriptor-proto-getter
const show = (v) => text(JSON.stringify(v)); class D { get value() { return 9 } get enumerable() { return true } }; const o = {}; Object.defineProperty(o, 'x', new D()); show([o.x, Object.keys(o)])
//@ regexp-indices
const show = (v) => text(JSON.stringify(v)); const m = /(a)(?<n>b)?/d.exec('a'); show([m.indices[0], m.indices[1], m.indices[2], m.indices.groups])
//@ array-join-cycle
const show = (v) => text(JSON.stringify(v)); const a = [], b = [a]; a.push(b); try { show(a.toString()) } catch (e) { show([e.name, e.message]) }
//@ array-find-captures
const show = (v) => text(JSON.stringify(v)); show([[1].find((v, i, a) => { a[i] = 9; return true }), [1, 2].findLast((v, i, a) => { a[i] = 9; return true })])
//@ string-lastindexof-position
const show = (v) => text(JSON.stringify(v)); show(['ababa'.lastIndexOf('a', 1), 'ababa'.lastIndexOf('a', -5), 'ababa'.lastIndexOf('b', 100), 'abc'.lastIndexOf('', 1), 'ababa'.lastIndexOf('a', NaN)])
//@ array-length-descriptor
const show = (v) => text(JSON.stringify(v)); const a = [1, 2, 3]; Object.defineProperty(a, 'length', { value: 1 }); show([a, a.length])
//@ regexp-matchall-lastindex
const show = (v) => text(JSON.stringify(v)); const r = /a/g; r.lastIndex = 2; show([[...'a_a'.matchAll(r)].map((m) => m.index), r.lastIndex])
//@ join-large
const a = []
for (let i = 0; i < 20000; i++) a.push(i % 3 ? 'w' + i : i)
const j = a.join(', ')
p(j.length, j.slice(0, 20), j.slice(-12), [1, [2, [3]], null, undefined, 'Ā'].join('-'), [].join(), [5].join('x'), [, 'a', ,].join('|'))
//@ replace-many
const words = []
for (let i = 0; i < 20000; i++) words.push('item' + i)
const s = words.join(' ')
p(s.replace(/\d+/g, '#').length, s.replace(/item(\d)/g, '<$1>').slice(0, 30), s.replaceAll('item', '').length, 'aĀa'.replace(/a/g, 'b'), 'xyz'.replace(/y/g, '$&$&'), 'Āb'.replace(/Ā/g, 'c'), 'abc'.replace(/x/g, 'y'), ''.replace(/(?:)/g, '-'))
//@ map-many-keys
const m = new Map()
for (let i = 0; i < 5000; i++) m.set('k' + i, i)
for (let i = 0; i < 5000; i += 3) m.delete('k' + i)
for (let i = 0; i < 100; i++) m.set('k' + i, -i)
const objs = []
for (let i = 0; i < 200; i++) {
  const o = { i }
  objs.push(o)
  m.set(o, i)
}
// Enough garbage that the collector runs and moves the object keys.
for (let r = 0; r < 40; r++) {
  const junk = []
  for (let i = 0; i < 15000; i++) junk.push({ i, s: 'x' + i })
}
let found = 0
for (const o of objs) if (m.get(o) === o.i) found++
m.set(-0, 'zero')
m.set(NaN, 'nan')
const st = new Set()
for (let i = 0; i < 3000; i++) st.add(i % 1000)
p(m.size, m.get('k' + '49' + '99'), m.get('k3'), m.has('k0'), m.get('k1'), found, m.get(0), m.get(NaN), m.has({ i: 0 }), st.size, st.has(999), st.has(1000), [...m.keys()].slice(0, 3))
//@ object-assign-setters
let r = []
try { Object.assign(Object.freeze({ x: 1 }), { x: 2 }); r.push('no throw') } catch (e) { r.push(e.name) }
let got = 0
const t = { set y(v) { got = v } }
Object.assign(t, { y: 7 })
r.push(got, typeof Object.getOwnPropertyDescriptor(t, 'y').set)
p(r, { ...{ a: 1 } })
//@ regexp-empty-unicode-advance
p('\u{1F600}'.match(/(?:)/gu).length, '\u{1F600}'.split(/(?:)/u).length, [...'a\u{1F600}'.matchAll(/(?:)/gu)].map((m) => m.index), '\u{1F600}'.replace(/(?:)/gu, '-').length)
//@ array-concat-overflow
// zembed's heap cannot hold 2^29 elements and throws, where quickjs-ng builds them: the cell must
// survive either way, which a panic on the size overflow did not.
let survived
try {
  const a = new Array(2 ** 22)
  a.concat(...new Array(127).fill(a))
  survived = true
} catch (e) {
  // A heap too small for the input reports running out of memory, which the sim skips.
  survived = e instanceof RangeError || e.message
}
p(survived)
//@ array-from-length
const seen = []
const r = Array.from({ 0: 'a', 1: 'b', length: 1.5 }, (v, i) => { seen.push(i); return v })
text(JSON.stringify([r, seen, Array.from({ length: -3 }), Array.from({ length: '2' }), Array.from({ length: NaN }), Array.from({ 0: 1, length: 2.9 })]))
//@ number-digits-convert
const three = { valueOf: () => 3 }
const bad = { valueOf() { throw new Error('boom') } }
const out = [(1.23456).toFixed(three), (1.23456).toPrecision(three), (12345).toExponential(three), (255).toString({ valueOf: () => 16 })]
for (const f of [() => (1).toPrecision(bad), () => (1).toString(bad), () => (1).toString(NaN), () => (1).toPrecision(NaN), () => Infinity.toPrecision(NaN), () => Infinity.toExponential(bad), () => Number.prototype.toFixed.call('x', bad)]) {
  try { out.push(f()) } catch (e) { out.push(e.name + ': ' + e.message) }
}
text(JSON.stringify(out))
//@ function-index-keys
class C {
  static a() {}
  static [1]() {}
  static c() {}
  static [0]() {}
}
function f() {}
f[5] = 1
f.x = 2
text(Object.getOwnPropertyNames(C).join(), Object.getOwnPropertyNames(f).join())
//@ proxy-function-text
text(Function.prototype.toString.call(new Proxy(() => 1, {})), Function.prototype.toString.call(new Proxy(class {}, {})))
//@ function-meta-props
const out = []
const f = function named(a, b) {}
const n = Array.prototype.map
for (const fn of [f, n]) {
  try { fn.name = 'x' } catch (e) { out.push(e.name) }
  try { fn.length = 9 } catch (e) { out.push(e.name) }
  out.push(fn.name, fn.length, Object.prototype.hasOwnProperty.call(fn, 'name'), fn.hasOwnProperty('length'))
  out.push(delete fn.name, fn.hasOwnProperty('name'), fn.name, Object.getOwnPropertyNames(fn).join())
  Object.defineProperty(fn, 'name', { value: 'again', configurable: true })
  out.push(fn.name, Object.getOwnPropertyNames(fn).join(), delete fn.length, fn.length)
}
const g = () => {}
Object.defineProperty(g, 'length', { value: 4 })
out.push(g.length, Object.getOwnPropertyNames(g).join(), JSON.stringify(Object.getOwnPropertyDescriptor(g, 'name')))
text(JSON.stringify(out))
//@ primitive-conversion-natives
class P { constructor(x) { this.x = x } toString() { return 'P' + this.x } valueOf() { return this.x } }
const pv = new P(3)
const r = []
const t = (f) => { try { r.push(String(f())) } catch (e) { r.push('E ' + e.message) } }
t(() => String(pv)); t(() => [pv, pv].join('-')); t(() => `${pv}`); t(() => 'a' + pv); t(() => Math.abs(pv)); t(() => Math.max(pv, 1))
t(() => Number(pv)); t(() => parseInt(pv)); t(() => 'abc'.charAt(new P(1))); t(() => 'abc'.indexOf({ toString: () => 'c' })); t(() => [1, 2, 3].slice(new P(1)).join())
t(() => new Array(5).fill(0, new P(3)).join()); t(() => JSON.stringify({ a: pv })); t(() => isNaN(pv)); t(() => 'x'.repeat(pv)); t(() => [3, 1, 2].includes(new P(2))); t(() => new Date(new P(0)).getTime())
t(() => String.fromCharCode(new P(65))); t(() => [pv].toString()); t(() => Object.keys({ [pv]: 1 }).join()); t(() => ({ [pv]: 1 })['P3']); t(() => new Map([[pv, 1]]).size)
t(() => (255).toString(new P(16))); t(() => 'abc'.split({ toString: () => 'b' }).join('|')); t(() => encodeURIComponent(pv))
const big = []
for (let i = 0; i < 40; i++) big.push(Math.max(new P(i), new P(i + 1)) + 'abc'.indexOf({ toString: () => 'c' }) + [new P(i)].join())
text(r.join(' ; '), big.join(','))
//@ regexp-symbol-protocol
const log = []
const fake = {
  [Symbol.replace](s, r) { return `replace:${s}:${r}` },
  [Symbol.split](s, n) { return ['split', s, n] },
  [Symbol.search](s) { return 42 },
  [Symbol.match](s) { return ['match', s] },
}
p('abc'.replace(fake, 'x'), 'abc'.split(fake, 2), 'abc'.search(fake), 'abc'.match(fake))
const re = /b/g
re.exec = function (s) { log.push(this.lastIndex); return RegExp.prototype.exec.call(this, s) }
p(re.test('abc'), 'abcb'.replace(re, '[$&]'), 'abcb'.match(re), log.join())
class Sub extends RegExp { exec(s) { log.push('sub'); return super.exec(s) } }
p('a1b2'.split(new Sub('\\d')), log.slice(-1)[0], [...'a1b2'.matchAll(new Sub('\\d', 'g'))].map((m) => m[0]))
p(typeof RegExp.prototype[Symbol.split], RegExp.prototype[Symbol.replace].name, RegExp[Symbol.species] === RegExp)
const flagged = /x/
Object.defineProperty(flagged, 'global', { get() { throw new Error('global read') } })
try { flagged.flags } catch (e) { p(e.message) }
p('a-b'.replace(/(?<l>\w)-(\w)/, '$<l>|$2|$1|$$|$`'), 'aaa'.replace('a', (m, i, s) => `${m}${i}${s}`))
//@ builtin-methods-configurable
const d = Object.getOwnPropertyDescriptor(Array.prototype, 'map')
const m = RegExp.prototype[Symbol.match]
p(d.writable, d.enumerable, d.configurable, delete m.name, Object.prototype.hasOwnProperty.call(m, 'name'))
//@ array-holes
// An elision, a delete, and `new Array(n)` leave holes: absent keys that read as undefined.
const h = [1, , 3]
const d = [1, 2, 3]
delete d[1]
const n = new Array(3)
n[1] = 'x'
p(1 in h, h.length, Object.keys(h), Object.keys(d), Object.keys(n), JSON.stringify(h), String(n))
p(h.indexOf(undefined), h.includes(undefined), h.map((v) => v * 2), Object.entries(d))
const s = [3, , undefined, 1]
s.sort()
p(s.length, 2 in s, 3 in s, s[2], [, 'a'].concat([, 'b']).length, 0 in [, 'a'].concat([, 'b']))
//@ array-attributed-elements
// A non-writable element or an accessor element keeps its attributes and its index order.
const a = [1, 2, 3]
Object.defineProperty(a, 1, { value: 9, writable: false })
try { a[1] = 5 } catch (e) { p(e.name) }
p(a[1], a.join(), JSON.stringify(Object.getOwnPropertyDescriptor(a, 1)), Object.keys(a))
Object.defineProperty(a, 0, { get: () => 'g', enumerable: true, configurable: true })
p(a[0], a.join(), [...a], JSON.stringify(a), a.length)
//@ array-readonly-length
// A non-writable length rejects every write that would change it.
const r = [1, 2, 3]
Object.defineProperty(r, 'length', { writable: false })
for (const f of [() => r.push(4), () => { r.length = 1 }, () => { r[5] = 1 }, () => r.pop()]) {
  try { f(); p('no throw') } catch (e) { p(e.name) }
}
p(r.length, r[2], JSON.stringify(Object.getOwnPropertyDescriptor(r, 'length')))
try { Object.defineProperty([], 'length', { value: -1, configurable: true }) } catch (e) { p(e.name) }
//@ array-length-shrink-fixed
// A shrink stops above the last non-configurable element and throws.
const f = [1, 2, 3, 4]
Object.defineProperty(f, 1, { value: 2, configurable: false, writable: true, enumerable: true })
try { f.length = 0 } catch (e) { p(e.name) }
p(f.length, f.join())
//@ array-species
// slice, map, filter, and concat build their result with the receiver's species.
class X extends Array {}
const x = X.from([1, 2, 3])
p(x.slice(1) instanceof X, x.map((v) => v) instanceof X, x.filter(Boolean) instanceof X, x.concat([4]) instanceof X)
const plain = [1, 2]
plain.constructor = { [Symbol.species]: function (n) { return { n } } }
p(JSON.stringify(plain.map((v) => v * 10)), JSON.stringify(plain.filter(() => true)))
//@ string-box-readonly
// A String object's length and indices are read-only, so generic Array methods throw on one.
for (const m of ['push', 'pop', 'shift', 'unshift']) {
  try { Array.prototype[m].call(''); p(m, 'no throw') } catch (e) { p(m, e.name) }
}
const so = Object('ab')
try { so[0] = 'x' } catch (e) { p(e.name, so[0]) }
so[5] = 'y'
p(so[5], so.length, ({ length: 4.5, join: Array.prototype.join }).join())
//@ function-constructor
// Each Function constructor compiles its source text as one function of the global scope.
const add = new Function('a', 'b', 'return a + b')
p(add(1, 2), add.name, add.length, String(add))
const rest = Function('a, b = 2', '...c', 'return [a, b, c.length]')
p(rest(1, undefined, 3, 4), rest.length, typeof Function()(), Function('return this')() === globalThis)
const Gen = Object.getPrototypeOf(function* () {}).constructor
const Async = Object.getPrototypeOf(async function () {}).constructor
p([...Gen('a', 'yield a; yield a * 2')(3)], String(Async('return 1')), Async('return 1')() instanceof Promise)
class F extends Function {}
const f = new F('return 3')
p(f(), f instanceof F, f instanceof Function)
p(Function('return typeof notDeclared')(), Function({ toString: () => 'return 5' })())
//@ function-constructor-errors
// Source that does not parse fails, and so do parameters that close the function early.
// quickjs-ng compiles the joined text, so it accepts parameters and a body that close each
// other, such as '/*' and '*/){', where djs and zembed follow ECMA-262 and reject them.
for (const src of [['a', 'return a +'], ['a){', ''], ['a', 'b', '}']]) {
  try { Function(...src); p('compiled', src) } catch (e) { p(e.name) }
}
//@ eval-indirect
// Indirect eval reads global bindings, but keeps lexical declarations local to each call.
p(eval('1 + 1'), eval('let a = 2; a * 3'), typeof a, eval(42), eval('if (true) { 7 } else { 8 }'))
const twice = eval('(function (n) { return n * 2 })')
// eval is always indirect in djs and zembed, where quickjs-ng's `eval('this')` in a module is
// direct and reads undefined, so the case reads `this` through an indirect call only.
p(twice(4), String(twice), (0, eval)('typeof globalThis'), (0, eval)('this') === globalThis)
try { eval('1 +') } catch (e) { p(e.name) }
try { eval('null.x') } catch (e) { p(e.name) }
eval?.('var dynamicVar = 12; function dynamicRead() { return dynamicVar }')
p(dynamicRead(), Object.getOwnPropertyDescriptor(globalThis, 'dynamicVar').configurable)
eval?.('"use strict"; var dynamicVar = 99;')
p(dynamicRead(), Function('a', 'a', 'return a')(1, 7))
try { Function('a', 'a', '/* first */ "other"; "use strict";') } catch (e) { p(e.name) }
try { missingCellName = (globalThis.missingCellName = 5) } catch (e) { p(e.name, globalThis.missingCellName) }
//@ typeof-undeclared-nested
// typeof of an undeclared global inside a function reads "undefined" instead of throwing.
function probe() { return typeof notDefinedAnywhere }
const arrow = () => () => typeof alsoNotDefined
p(probe(), arrow()(), typeof notHere)
//@ regexp-property-escapes
const t = (re, ...ss) => ss.map((s) => re.test(s) ? 1 : 0).join('')
p(t(/^\p{Lu}$/u, 'A', 'a', 'É', '1'), t(/^\p{Ll}$/u, 'A', 'a', 'ß'), t(/^\P{L}$/u, 'a', '1', ' '), t(/^\p{L}+$/u, 'héllo', 'ab1'))
p(t(/^\p{gc=Nd}+$/u, '0123', '٣٤', 'x'), t(/^\p{General_Category=Punctuation}$/u, '!', 'a'), t(/^\p{LC}$/u, 'a', 'ʰ'), t(/^\p{Z}$/u, ' ', '\u2028', 'a'))
p(t(/^\p{Script=Greek}+$/u, 'αβγ', 'abc'), t(/^\p{sc=Latn}$/u, 'a', 'α'), t(/^\p{scx=Hira}$/u, 'あ', '\u30FC', 'a'), t(/^\p{sc=Hira}$/u, '\u30FC'), t(/^\p{scx=Zyyy}$/u, '\u30FC', '\u3001', '!'))
p(t(/^\p{ASCII}$/u, 'a', 'é'), t(/^\p{Any}$/u, '\u{10FFFF}'), t(/^\p{Assigned}$/u, 'a', '\u0378'), t(/^\p{White_Space}$/u, '\t', 'a'), t(/^\p{space}$/u, ' '))
p(t(/^\p{ID_Start}$/u, 'a', '_', '1'), t(/^\p{IDC}$/u, '1', '_', '-'), t(/^\p{Emoji_Presentation}$/u, '😀', 'a'), t(/^\p{Hex}+$/u, 'dead', 'beefz'))
p(t(/^[\p{Lu}\d]+$/u, 'AB12', 'ab'), t(/^[^\p{L}]+$/u, '123', 'a1'), t(/^\p{Lu}$/ui, 'a', 'A'), t(/^\P{Lu}$/ui, 'a', 'A', '1'), t(/^[\P{Ll}]$/ui, 'a'))
p('Grüße, Welt!'.replace(/\p{L}+/gu, (w) => w.length), 'a1b2'.match(/\p{N}/gu), /\p{Lu}/.test('p{Lu}'), /[\p{Lu}]/.test('p'))
for (const src of ['\\p{Foo}', '\\p{Script=Foo}', '\\p{gc=Foo}', '\\p', '\\p{L', '\\p{Script}', '\\P{Basic_Emoji}', '[\\p{L}-z]']) {
  try { new RegExp(src, 'u'); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//@ regexp-unicode-sets
const v = (re, ...ss) => ss.map((s) => re.test(s) ? 1 : 0).join('')
p(v(/^[\p{L}--\p{Lu}]$/v, 'a', 'A', '1'), v(/^[[a-z]&&[aeiou]]$/v, 'a', 'b'), v(/^[\d--[05]]$/v, '1', '5'), v(/^[[a-z]--[aeiou]--[xyz]]$/v, 'b', 'a', 'x'))
p(v(/^[\q{abc|d}x]$/v, 'abc', 'd', 'x', 'ab'), 'xabcd'.match(/[\q{abc|ab}]/v)[0], 'zab'.replace(/[\q{ab|a}b]/gv, '-'), v(/^[\q{}a]$/v, '', 'a'))
p(v(/^\p{RGI_Emoji}$/v, '😀', '👨‍❤️‍👨', '🇧🇪', '#️⃣', 'a'), v(/^[\p{RGI_Emoji_Flag_Sequence}--\q{🇧🇪}]$/v, '🇧🇪', '🇫🇷'), v(/^\p{Basic_Emoji}$/v, '⌚', '™️'))
p(v(/^[^\q{k}]$/vi, 'K', 'k', 'x'), v(/^[\q{ab}]$/vi, 'AB'), v(/^[[a-z]--\q{K}]$/vi, 'k', 'K', 'j'), v(/^[^[a-z]]$/vi, 'A', '1'), v(/^\P{Lu}$/vi, 'a', 'A', '1'))
p(v(/^[[\p{ASCII}&&\p{L}]--[a-f]]+$/v, 'xyz', 'abc'), v(/^[\w--\d]+$/v, 'ab_', 'a1'), /[\q{abc}]+/v.exec('abcabcx')[0])
for (const src of ['[^\\p{RGI_Emoji}]', '[a&&&b]', '[a-z--b]', '[(]', '[a--]', '[a&&b-c]', '[[a]', '[\\q{a]', '[a!!b]', '\\q{a}', '[\\d-z]']) {
  try { new RegExp(src, 'v'); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//@ regexp-group-names
for (const src of ['(?<a>x)', '(?<$_é>x)', '(?<ä1>x)', '(?<\\u0041>x)', '(?<a\\u200Db>x)', '(?<1a>x)', '(?<a-b>x)', '(?<\u2118>x)', '(?<a\u00B7>x)', '(?<\u00B7a>x)']) {
  try { p(src, new RegExp(src, 'u').exec('x').groups !== undefined) } catch (e) { p(src, e.name, e.message) }
}
//@ call-many-arguments
const big = Array.from({ length: 3000 }, (_, i) => i % 50 + 65)
const f = function (...xs) { return xs.length + (this ? this.k : 0) }
p(Math.max.apply(null, big), Math.min(...big), String.fromCharCode(...big).length, String.fromCodePoint(...big).slice(-3))
p(f.bind({ k: 1 }, ...big)(...big), Reflect.construct(function (...xs) { this.n = xs.length }, big).n, f.apply({ k: 2 }, { length: 400 }))
try { Math.max.apply(null, new Array(70000).fill(1)); p('ok') } catch (e) { p(e.name, e.message) }
//@ regexp-constructor-protocol
const re = /a/g
const like = { [Symbol.match]: true, source: 'x+', flags: 'i', constructor: RegExp }
p(RegExp(re) === re, new RegExp(re) === re, RegExp(re, 'y').flags, RegExp(like) === like, String(new RegExp(like)), String(RegExp(like, 'g')))
const off = /b/m
off[Symbol.match] = false
p(RegExp(off) === off, String(RegExp(off)), String(new RegExp({ source: 'z', toString() { return 'w' } })))
class R extends RegExp {}
p(Object.getPrototypeOf(new R(/c/y)) === R.prototype, new R(/c/y).flags, JSON.stringify(Object.getOwnPropertyDescriptor(/d/, 'lastIndex')))
let reads = 0
const nonGlobal = /e/
nonGlobal.lastIndex = { valueOf() { reads++; return 0 } }
p(nonGlobal.exec('xe').index, nonGlobal.exec('x'), reads)
const dup = /(?<y>a)|(?<y>b)/
p(dup.exec('b').groups.y, 'b'.replace(dup, '[$<y>]'), 'ab'.replaceAll(/(?<y>a)|(?<y>b)/g, '[$<y>]'), /(?<y>a)|(?<y>b)/d.exec('b').indices.groups.y)
const r2 = /./
r2.exec = () => ({ length: 1, 0: '', index: 0, groups: null })
try { r2[Symbol.replace]('bar', '$<x>'); p('ok') } catch (e) { p(e.name) }
p(r2[Symbol.replace]('bar', (...args) => args.length))
const pushDesc = Object.getOwnPropertyDescriptor(Array.prototype, 'push')
delete Array.prototype.push
let poisoned
try { poisoned = ['1a2'.replace(/a/g, 'b'), '1a2'.replace(/a/, () => 'c'), 'x-y'.split(/-/).length, /(a)/[Symbol.replace]('1a2', '$1b')] } catch (e) { poisoned = e.name }
Object.defineProperty(Array.prototype, 'push', pushDesc)
p(poisoned)
p('ab'.split(/b/y), 'a-b-c'.split(/-/y), 'xaybz'.split(/[ab]/y, 2))
const SavedRegExp = RegExp
const pattern = /q/
globalThis.RegExp = function () { return { replaced: true } }
let saved
try { saved = [SavedRegExp(pattern) === pattern, String(new SavedRegExp(pattern, 'g')), String(SavedRegExp({ [Symbol.match]: true, source: 's', flags: '' }))] } finally { globalThis.RegExp = SavedRegExp }
p(saved)
//@ array-generic-protocol
const like = { length: 3, 0: 'a', 2: 'c' }
p(Array.prototype.map.call(like, (v) => v + '!'), Array.prototype.filter.call('abc', (c) => c !== 'b'), Array.prototype.reduce.call({ length: 3, 1: 5, 2: 6 }, (a, b) => a + b))
const order = []
const tracked = { get length() { order.push('length'); return 1 }, 0: 1 }
try { Array.prototype.map.call(tracked, null) } catch (e) { order.push(e.name) }
p(order.join(','), [, 2, 3].reduce((a, b) => a * b), Array.prototype.every.call(true, () => false), Array.prototype.some.call({ length: '2', 1: 1 }, (v) => v === 1))
p(Array.prototype.toSorted.call({ length: 3, 0: 'b', 2: 'a' }), Array.prototype.toReversed.call({ length: 2, 0: 1 }), Array.prototype.findLast.call({ length: 2, 0: 4, 1: 5 }, (v) => v < 5))
class Sub extends Array {}
const spread = { length: 2, 0: 'x', 1: 'y', [Symbol.isConcatSpreadable]: true }
const notSpread = [1, 2]
notSpread[Symbol.isConcatSpreadable] = false
p([0].concat(spread).length, [0].concat(notSpread).length, new Sub(1).concat([2]) instanceof Sub, [1].concat(2, [3, [4]]))
const holes = [0, , 2]
Array.prototype[1] = 'proto'
const viaProto = [[].concat(holes).hasOwnProperty(1), [].concat(holes)[1]]
delete Array.prototype[1]
p(viaProto, [].concat(holes).hasOwnProperty(1))
try { Number({ valueOf: null, toString: null }); p('no') } catch (e) { p(e.name) }
try { p(`${Object.create(null)}`) } catch (e) { p(e.name) }
Array.prototype[Symbol.isConcatSpreadable] = false
const protoSpread = [1].concat([2], 3)
delete Array.prototype[Symbol.isConcatSpreadable]
p(protoSpread.length, protoSpread[0], [1].concat([2]).length)
Object.defineProperty(Array.prototype, 0, { get() { throw new Error('read') }, configurable: true })
p([1, 2].reduce((x, y) => x + y), [1, 2].reduceRight((x, y) => x + y))
delete Array.prototype[0]
const RealArray = Array
const realIsArray = Array.isArray
RealArray.isArray = () => false
globalThis.Array = function () { throw new Error('replacement') }
p(JSON.stringify([[1, 2].toReversed(), [2, 1].toSorted(), [1].flatMap((x) => [x, x])]))
globalThis.Array = RealArray
const RealObject = Object
globalThis.Object = () => ({ length: 0 })
p(JSON.stringify([1, 2].map((x) => x * 2)), [3].indexOf(3))
globalThis.Object = RealObject
RealArray.isArray = realIsArray
//@ early-names
for (const src of ['var eval = 1', 'arguments += 1', 'eval++', '--arguments', 'function f(eval) {}', '[arguments] = [1]', '({ eval } = {})', 'let { arguments } = {}', 'try {} catch (eval) {}', 'function arguments() {}', '(eval) => 1', 'eval => 1', 'for (eval of []) ;', 'eval = 1', 'var x = eval', 'x.eval = 1', 'arguments.length']) {
  try { new Function('"use strict"; ' + src); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//@ paren-targets
const pt = { b: 1, m() { return this === pt } }
;(pt.b) = 2
let px
;(px) = 3
;((pt.b)) += 1
p(pt.b, px, (pt.m)(), delete (pt.b), 'b' in pt, typeof (undeclaredName))
for (const src of ['(a, b) = 1', '(a?.b) = 1', '(a + b) = 1', '(f()) = 1', 'this = 1', '(this) = 1', 'this++', '(this) += 1']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//@ class-private-names
class Outer {
  static #m = 'outer'
  static read(o) { return o.#m }
  static Inner = class { #m = 'inner'; static read(o) { return o.#m } }
}
const t = (f) => { try { return f() } catch (e) { return e.name } }
p(Outer.read(Outer), Outer.Inner.read(new Outer.Inner()), t(() => Outer.Inner.read(Outer)))
const make = () => class { #x = 1; static has(o) { return #x in o } }
const A = make(), B = make()
p(A.has(new A()), A.has(new B()), B.has(new B()))
class Shared { #m() { return 1 } static same(a, b) { return a.#m === b.#m } }
p(Shared.same(new Shared(), new Shared()))
class Early { f = this.#g(); #g() { return 'method before field' } }
p(new Early().f)
class Base { hi() { return 'base' } }
class Sub extends Base { #m() { return super.hi() } run() { return this.#m() } }
p(new Sub().run())
class Esc { #\u{6F} = 'o'; get() { return this.#o } }
p(new Esc().get(), Reflect.ownKeys(new Esc()).length, Object.getOwnPropertySymbols(new Esc()).length)
class Ret { constructor(o) { return o } }
class Twice extends Ret { #f = 1 }
const shared = {}
new Twice(shared)
p(t(() => new Twice(shared)))
class Acc { get #v() { return 7 } set #v(x) { this.y = x } run() { this.#v = 2; return [this.#v, this.y] } }
p(JSON.stringify(new Acc().run()))
class StrCtor { 'constructor'() { this.made = true } }
p(new StrCtor().made)
for (const src of ['class C { static prototype() {} }', 'class C { constructor = 1 }', "class C { 'constructor' = 1 }", 'class C { static prototype = 1 }', 'class C { constructor() {} constructor() {} }', 'class C { #constructor }', "class C { get 'constructor'() {} }", 'class C { \\u200C_a }', 'class C { #\\u200C_a }', 'class C { static constructor() {} }', "class C { static 'prototype'() {} }"]) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//@ param-scope
const t = (f) => { try { return f() } catch (e) { return e.name } }
p(t(() => ((a = b, b) => a)()), t(() => ((a = a) => a)()), ((a, b = a) => b)(3))
p(t(() => (({ x } = y, y) => x)()), ((x, y = () => x) => y())(5), t(() => ((...r) => r.length)(1, 2)))
var x = 'outside'
let probe
function f(a = () => x) { var x = 'inside'; probe = () => x; return a() }
p(f(), probe())
function g(n, k = 1) { var n; return n }
p(g(7), (function (q = 2) { var q = q + 1; return q })(), (function ({ a }) { var a; return a })({ a: 9 }))
function h(d = 0) { function inner() { return 'fn' } return inner() }
p(h())
function* gen(a = 0) { var x = a; yield x; yield 2 }
const it = gen(1)
p(it.next(), it.return(9), it.next(), [...gen()])
const { m = () => 'arrow', ...others } = { z: 1 }
p(m(), others, `${((k = () => 4) => k())()}`, (x => x)(6), ((u = (v) => v * 2) => u(3))())
for (const src of ['function f(a = 1) { let a }', 'function f(a = 1) { const a = 2 }', 'function f(a = 1) { var a }', 'function f(a = 1) { { let a } }', 'function f({ a }) { var a }']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
for (const src of ['return (await) => 1', 'async (a = (await) => 1) => 1', 'async (a = (...await) => 1) => 1']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//@ early-numbers
for (const src of ['1__0', '0x_1', '1_', '0_1', '00_1', '08_1', '1._5', '1_.5', '1e_5', '1_e5', '1e+_5', '0x1_', '1_n', '0b_1', '1_000', '0x1_F', '1e1_0', '0.0_1', '1_0n', '0b1_0', '0o7_7', '.1_2', '1.2_3e4_5']) {
  try { p(src, new Function('return ' + src)()) } catch (e) { p(src, e.name, e.message) }
}
//@ early-private-delete
for (const src of ['class C { #m; f() { delete ((this.#m)) } }', 'class C { #m; f() { delete (this.#m) } }', 'class C { #m; f() { delete (0, this.#m) } }', 'class C { #m; f() { delete (this.#m).x } }', 'class C { #m; f() { delete ((this.#m.x)) } }', 'class C { #m; f() { delete (true && this.#m) } }', 'class C { #m; f() { delete (!this.#m) } }', 'class C { #m; f() { delete this.#m } }', 'delete (/]/)', 'delete (/\\d/)', 'delete (0, /)/)']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//@ find-lanes
const h = 'ab'.repeat(40) + 'abc' + 'x'.repeat(70) + 'zq'; const r = []; for (const n of ['abc', 'a', 'q', 'zq', 'xz', 'bx', 'x'.repeat(33), 'x'.repeat(71), 'qq', h.slice(70, 110)]) r.push([h.indexOf(n), h.indexOf(n, 81), h.includes(n, 150), h.lastIndexOf(n)]); for (let k = 0; k < 70; k++) r.push(('y'.repeat(k) + 'ab').indexOf('ab', k > 3 ? k - 3 : 0)); p([r, h.split('x'.repeat(10)).length, h.replaceAll('ab', '-').length, h.indexOf('abc', 500)])
//@ case-unchanged
const d = '0123456789,'.repeat(9); const l = 'mixed Case and more letters, past one vector of bytes'; p([d.toUpperCase() === d, d.toLowerCase().length, l.toUpperCase(), l.toLowerCase(), l.toUpperCase().toLowerCase() === l.toLowerCase(), 'a@[`{z'.repeat(9).toUpperCase(), 'A@[`{Z'.repeat(9).toLowerCase(), ('ß' + 'a'.repeat(40)).toUpperCase(), ('É' + 'B'.repeat(40)).toLowerCase(), ('0'.repeat(40) + 'ab').toUpperCase(), ('0'.repeat(40) + 'AB').toLowerCase()])
//@ regexp-span
const s = 'a12 3456 7 89012345 x0'; p(s.replace(/\d+/g, '#'), s.match(/\d{3,}/g), s.match(/\d{2,3}/g), s.match(/[a-x]+/g), s.split(/\s+/), [...s.matchAll(/\d{4}/g)].map((m) => m.index), /\d+/.exec('ab'), 'é1ü22'.replace(/[0-9]+/g, '<$&>'), s.search(/9+/), 'aaa'.replace(/a*?/g, '-'), 'aaa'.match(/a+?/g))
//@ regexp-word-start
const s = 'foofoo foo _foo é foo9 foo'; p(s.match(/\bfoo/g), [...s.matchAll(/\bfoo\d?/g)].map((m) => m.index), s.match(/\Bfoo/g), s.replace(/\b[a-z]+/g, 'W'), 'xé y'.match(/\b\w/g), s.match(/\b(?:foo)/g), 'a-b c'.match(/\b[a-z-]+/g), 'ab-cd.e'.match(/\b[-.]\w/g))
//@ split-byte
const s = 'é' + 'x'.repeat(62) + 'éé' + 'z'.repeat(63) + 'éaé'
p(s.split('é'), s.split('é', 2), s.split('é', s.length), s.split('!'), 'é'.repeat(65).split('é'))
const parts = s.split('é')
const sizes = []
for (const part of parts) {
  sizes.push(part?.length)
  if (sizes.length === 1) delete parts[2]
  if (sizes.length === 4) parts.push('last')
}
p(sizes)
//@ regexp-range-loop
const s = '1234567 1234 123 12 1'
p(s.match(/\d{2,4}\d/g), s.match(/\d{2,4}?\d/g), s.match(/\d{2,4}7/g))
p('éÿX'.match(/[À-ÿ]+X/), 'AAz'.match(/[a-z]+z/i), s.match(/(?<=\d{2,4}) /g))
//@ array-copy-species
const a = [1, 2, 3]
a.constructor = { [Symbol.species]: function (n) { this.size = n } }
const part = a.slice(1)
const removed = a.splice(0, 1)
p(part.size, part[0], removed.size, removed[0], a)
//= 2 | 2 | 1 | 1 | [2,3]
const source = { length: 3, get 1() { throw 'discarded' }, 2: 7 }
const copy = Array.prototype.with.call(source, 1, 4)
p(0 in copy, copy, Array.prototype.toSpliced.call(source, 1, 1))
//= true | [null,4,7] | [null,7]
