//@ arithmetic
text(1 + 2, 7 / 2, 2 ** 10, -7 % 3, 0.1 + 0.2, 1 / 0, -1 / 0, 0 / 0)
//@ native-construction-and-numbers
let rejected = 0
for (const method of [Math.abs, String.raw, Date.prototype.toLocaleString]) {
  try { new method() } catch (e) { if (e instanceof TypeError) rejected++ }
}
text([rejected, new (Array.bind(null, 2))().length, 0e+5, Math.round(2 ** 52 + 1)].join(':'))
//@ numeric-back-edges
let a = 13, b = 5, i = 300, stop = 0
while (i >= stop) {
  a = (a * 31 - b) % 701
  b = (a + b * 7) % 97
  i--
}
text([a, b, i, 1 / (-12 % 3), 1 % 0.1, 1e100 % 3, 7 % Infinity].join(':'))
function bits(mask) {
  let total = -0.25
  for (let j = 17; j < 903; j++) total += j & mask
  return total
}
text([bits(-3.5), bits(4294967303), bits(Infinity), bits(2147483647.75)].join(':'))
let x = -9
for (let j = 0; j < 501; j++) x = ((x << 3) ^ (x >>> 7) | j) >> 1
text(x)
//@ register-field-guards
const rows = []
let calls = 0
for (let i = 0; i < 601; i++) rows.push(i % 2 ? { b: 7, a: i } : { a: i, b: 3 })
rows[287] = { get a() { calls++; return 13 }, b: 4 }
rows[430] = Object.create({ a: 8, b: 5 })
rows[544] = { a: { valueOf() { calls++; return 11 } }, b: 6 }
function score(row) { return row.a * row.b - row.a }
function total() {
  let sum = 0
  for (let i = 0; i < rows.length; i++) sum += score(rows[i])
  return sum
}
text([total(), calls].join(':'))
//@ register-literal-escape
let previous
function collect(n) {
  let sum = 0
  for (let i = 7; i < n; i++) {
    const pair = { lo: i & 15, hi: 17 }
    if (pair !== previous) sum += pair.hi - pair.lo
    previous = pair
  }
  return [sum, previous.lo, previous.hi]
}
function publish(n) {
  let same = 0
  for (let i = 0; i < n; i++) {
    const row = [i & 3, 12]
    previous = row
    if (row !== previous) same++
  }
  return [same, previous]
}
text(JSON.stringify([collect(709), collect(315), publish(421), { a: 4, '\u0061': 9 }]))
function closures(n) {
  let sum = 0
  for (let i = 5; i < n; i++) {
    const fn = () => (i ^ 11) - 3
    if (fn !== previous) sum += fn()
    previous = fn
  }
  return [sum, previous()]
}
text(JSON.stringify([closures(430), closures(904)]))
//@ register-string-length
function sizes(table) {
  let n = 3
  for (let i = -7; i < 543; i++) n += (table[i & 3] + table[(i + 2) & 3]).length
  return n
}
let calls = 0
text([sizes(['', 'long', 'ü', '\u{10000}']), sizes(['abc', 'x', 'ab', 'z']),
  sizes(['p', 'qr', 'abcd', { toString() { calls++; return 'st' } }]), calls].join(':'))
//@ register-coercion
function change(a, b) {
  a++
  b = a - b
  return [a, b].join(':')
}
const order = []
const value = n => ({ valueOf() { order.push(n); return n } })
text([change(12, 3), change(9n, 6n), change(value(21), value(5)), order].join('|'))
//@ register-leaf-guards
let leaf = (a, b) => b
const parent = { f() { return 3 } }
const receiver = Object.create(parent)
function sum() {
  let s = 1
  for (let i = 0; i < 409; i++) s += leaf(13, i & 7) + receiver.f()
  return s
}
text(sum())
leaf = (a, b) => a
parent.f = () => -8
text(sum())
let reads = 0
Object.defineProperty(receiver, 'f', { get() { reads++; return parent.f } })
text([sum(), reads].join(':'))
//@ local-immediates
function descend(n, d) {
  if (n <= 0) return d
  return descend(n - 1, d + 2)
}
text([descend(100, 2), descend(2, 'a'), descend(2, { valueOf() { return 7 } })].join(':'))
//@ strings
const s = 'hello world'
text(s.toUpperCase(), s.slice(-5), s.split(' ').join('-'), s.indexOf('o'), s.at(-1), `${s.length}!`)
//@ objects
const o = { a: 1, b: { c: [1, 2, 3] }, 'd-e': null }
text(JSON.stringify(o), Object.keys(o).join(), o.b.c.length, 'a' in o, o?.x?.y)
//@ arrays
const a = [5, 3, 9, 1]
text(a.map((x) => x * 2), a.filter((x) => x > 2), a.slice().sort((x, y) => x - y), a.reduce((s, x) => s + x, 0))
//@ closures
const make = () => { let n = 0; return () => ++n }
const f = make()
f(); f()
text(f())
//@ loops
let out = []
for (let i = 0; i < 3; i++) out.push(() => i)
for (const x of [1, 2]) out.push(() => x * 10)
text(out.map((g) => g()).join(','))
//@ destructuring
const { a: x, b: [y, ...rest] = [], ...others } = { a: 1, b: [2, 3, 4], c: 5, d: 6 }
text(x, y, rest, JSON.stringify(others))
//@ spread
const xs = [1, 2, 3]
text(Math.max(...xs), [...xs, ...'ab'].length, JSON.stringify({ ...{ a: 1 }, b: 2 }))
//@ throw-error
function f() { throw new Error('boom') }
f()
//@ throw-type
null.x
//@ throw-value
throw 42
//@ try-catch
try { JSON.parse('{') } catch (e) { text(e.name, e.message) }
//@ finally
const r = (() => { try { return 1 } finally { text('fin') } })()
text(r)
//@ await-tool
const v = await tools.echo({ a: 1 })
text(JSON.stringify(v))
//@ await-parallel
const [p, q] = await Promise.all([tools.echo(1), tools.echo(2)])
text(p + q)
//@ await-fail
try { await tools.fail('nope') } catch (e) { text(e.message) }
//@ map-set
const m = new Map([[1, 'a'], [2, 'b']])
const st = new Set([1, 2, 2, 3])
text(m.get(2), m.size, st.size, [...st].join(), [...m.keys()].join())
//@ regexp
const re = /(\d+)-(\w+)/g
text('12-ab 34-cd'.replace(re, '$2:$1'), '12-ab'.match(/(\d+)/)[1], /^a.c$/s.test('a\nc'))
//@ json
text(JSON.stringify({ a: [1, { b: 2 }], c: 'x' }, null, 2))
//@ typeof
text(typeof 1, typeof 'a', typeof {}, typeof null, typeof undefined, typeof (() => 1), typeof undeclared)
//@ numbers
text((255).toString(16), (3.14159).toFixed(2), Number('0x10'), parseInt('42px'), parseFloat('3.5e2'), (1e21).toString())
//@ date
text(new Date(0).toISOString(), new Date(Date.UTC(2020, 1, 29)).getUTCDay())
//@ async-fn
async function g(x) { const y = await tools.echo(x); return y + 1 }
text(await g(1), await g(10))
//@ promise-order
const log = []
Promise.resolve().then(() => log.push('a'))
queueMicrotask?.(() => log.push('b'))
await null
log.push('c')
text(log.join())
//@ optional-chain
const z = { f: null }
text(z.f?.g, z.g?.(), z?.['f'], z.f ?? 'dflt')
let reads = 0
const key = { toString() { reads++; return 'n' } }
const obj = { n: 4, read() { return this.n } }
const old = obj[key]++
const tag = parts => parts
function site() { return tag`a${reads}` }
text([old, reads, (obj?.read)?.(), site() === site(), delete obj?.n, 'n' in obj].join(':'))
//@ labels-switch
let t = ''
switch (3) { case 1: t += '1'; case 3: t += '3'; case 4: t += '4'; break; default: t += 'd' }
text(t)
//@ syntax-error
let = = 1
//@ ref-error
text(nope)
//@ tdz
text(later); let later = 1
//@ const-assign
const c = 1; c = 2
//@ captured-global-write
const r = []; try { (() => --Infinity)() } catch (e) { r.push(e.message) } try { (() => () => { NaN = 2 })()() } catch (e) { r.push(e.message) } try { (() => { undeclared = 1 })() } catch (e) { r.push(e.message) } text(r.join())
//@ convert-toprimitive
const show = (v) => text(JSON.stringify(v)); const o = { [Symbol.toPrimitive](h) { return 'custom-' + h } }; show([String(o), `${o}`, o + '', +{ [Symbol.toPrimitive]() { return 5 } }])
//@ convert-valueof-numeric
const show = (v) => text(JSON.stringify(v)); const o = { valueOf() { return 5 } }; let p = { valueOf() { return 1 } }; p++; show([+o, -o, o * 2, o - 1, o < 6, o > 6, Number(o), o == 5, o != 5, o == null, null == o, o ** 2, o % 3, o | 0, ~~o, p])
//@ convert-toprimitive-hints
const show = (v) => text(JSON.stringify(v)); const log = []; const o = { [Symbol.toPrimitive](h) { log.push(h); return h === 'number' ? 3 : 'x' } }; show([o * 1, `${o}`, o + 1, o < 4, o == 'x', log])
//@ convert-toprimitive-bad
const show = (v) => text(JSON.stringify(v)); try { +{ [Symbol.toPrimitive]: 1 } } catch (e) { show(e.name) } try { +{ [Symbol.toPrimitive]() { return {} } } } catch (e) { show(e.name) }
//@ var-redeclare
var n = 1; var n
function f(x) { var x; return x }
text(String(n) + ' ' + f(5))
//@ var-captured
function f(a) { var a; return () => a }
function g() { for (var i = 0; i < 3; i++) {} return () => i }
var top = 4
const h = () => top++
h()
function k() { var n; const set = (v) => { n = v }; set(5); return n }
text(f(3)(), g()(), top, k())
//@ logical-assign-members
const o = { x: 1, y: 0, z: null }
const a = [0, 5]
const r = [o.x &&= 2, o.y ||= 3, o.z ??= 4, o.x &&= 0, a[0] ||= 7, a[1] ||= 9]
class C {
  #v = 0
  get #w() { return this.#v }
  set #w(x) { this.#v = x }
  m() { return [this.#v ||= 6, this.#w &&= 8, this.#w ??= 1, this.#v] }
}
const f = () => o.y &&= 10
text(JSON.stringify([r, o, a, new C().m(), f(), o.y]))
//@ escaped-identifier-names
const o = { \u0069f: 1, \u{63}lass: 2 }
o.bre\u0061k = 3
const v\u0061lue = 4
class C { \u0063onst() { return 5 } }
text([o.if, o.class, o.break, value, new C().const(), Object.keys(o).join()].join(' '))
//@ regexp-literal-in-lookahead
const seen = []
try {
  if (seen.length === 0) /[0-9A]/.test('1') && seen.push('if')
  {}
  /[a-z9A]+/.test('x') && seen.push('block')
} finally {
  seen.push('finally')
}
const arrow = (f = function () { if (false) { /[0-9A]/.test('') } return 2 }) => f()
const ratio = { n: 4 }.n / 2
text([seen.join(), arrow(), ratio, (6) / 3].join(' '))

//@ shared-string-constants
// A narrow 'ab' and a wide '\u6261' hold the same bytes, and names double as constants.
function v() { return 'v' }
const narrow = 'ab'
const wide = '\u6261'
const pair = { ab: 1, '\u6261': 2 }
const names = [v.name, v(), 'v', (function ab() {}).name, (() => 0).name]
text([narrow, wide, narrow === wide, narrow.length, wide.charCodeAt(0), pair.ab, pair['\u6261'], Object.keys(pair).join('|'), names.join(',')].join(' '))
//@ number-and-string-constants
// Code shares constants by key, and these string units equal the bits of 1.5 (0x3FF8 last).
const units = '\0\0\0\u3ff8'
const half = 1.5
text([typeof units, typeof half, half + 1.5, units.length, units.charCodeAt(3)].join(' '))
//= string number 3 4 16376
