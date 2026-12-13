const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ b1-1
show([[1, 2, 3].with(1, 9), [1, 2, 3].with(-1, 0), [1, 2, 3, 4].toSpliced(1, 2, 'a'), [1, 2, 3].toSpliced(1), [1, 2, 3, 4, 5].copyWithin(0, 3), [1, 2, 3, 4, 5].copyWithin(1, 0, 3), [1, 'a', null].toLocaleString()])
//@ b1-2
[1].with(5, 1)
//@ b1-3
show(['a\uD800b'.isWellFormed(), 'ab'.isWellFormed(), 'a\uD800b'.toWellFormed(), String.prototype.trimLeft === String.prototype.trimStart, String.prototype.trimLeft.name, ' x '.trimRight()])
//@ b1-4
show(['x'.anchor('a"b'), 'x'.bold(), 'x'.link('u'), 'x'.fontsize(3), String.prototype.anchor.name, String.prototype.sup.length])
//@ b1-5
show([Math.acosh(2), Math.asinh(1), Math.atanh(0.5), Math.imul(3, 4), Math.imul(0xffffffff, 5), Math.f16round(1.337), Math.f16round(65520)])
//@ b1-6
const { promise, resolve } = Promise.withResolvers(); resolve(4); show([await promise, await Promise.try((a) => a * 2, 5)])
//@ b1-7
await Promise.try(() => { throw new Error('t') })
//@ b1-8
const m = new Map(); show([m.getOrInsert('a', 1), m.getOrInsert('a', 2), m.getOrInsertComputed('b', (k) => k + '!'), [...m]])
//@ b1-9
const a = new Set([1, 2, 3]); const b = new Set([2, 3, 4]); show([[...a.union(b)], [...a.intersection(b)], [...a.difference(b)], [...a.symmetricDifference(b)], a.isSubsetOf(b), new Set([2]).isSubsetOf(a), a.isSupersetOf(new Set([1])), a.isDisjointFrom(new Set([9]))])
//@ b1-10
new Set([1]).union([1])
//@ b1-11
show([RegExp.escape('a.b*c'), RegExp.escape('1 + 2'), RegExp.escape('foo-bar'), RegExp.escape('x\n')])
show([RegExp.escape('\uD800x'), RegExp.escape('a\uDFFF'), RegExp.escape('\uDC00\uD800')].map((s) => JSON.stringify(s)))
//@ b1-12
show([Error.isError(new TypeError()), Error.isError({}), Error.isError(Object.create(Error.prototype))])
//@ b2-1
new Set([1]).union({ size: 'x', has() {}, keys() {} })
//@ b2-2
new Set([1]).union({ size: 1, has: 1, keys() {} })
//@ b2-3
new Set([1]).union({ size: 1, has() {} })
//@ b2-4
new Set([1]).union({ size: -1, has() {}, keys() {} })
//@ b2-5
new Set([1]).union(null)
//@ args-1
function f(a) { return [arguments.length, arguments[0], arguments[2], Array.isArray(arguments), [...arguments], typeof arguments, Object.prototype.toString.call(arguments), JSON.stringify(arguments), Object.getOwnPropertyNames(arguments)] } show(f(1, 2, 3))
//@ args-2
function f() { const g = () => arguments[1]; return g(9) } show(f('a', 'b'))
//@ args-3
show(typeof arguments)
//@ args-4
function f(a = arguments.length) { return a } show([f(), f(5)])
//@ args-5
function f() { arguments.callee }  f()
//@ args-6
function f(a) { a = 5; return arguments[0] } show(f(1))
//@ args-7
async function f() { await null; return arguments[0] } show(await f(7))
//@ args-8
function* g() { yield arguments[0] } show([...g(3)])
//@ args-9
class A { m() { return arguments.length } } show(new A().m(1, 2))
//@ args-10
function f() { return Array.prototype.slice.call(arguments, 1) } show(f(1, 2, 3))
//@ args-11
function f(a) { return x; let x = 1 } f(1, 2)
//@ args-12
function f(a) { let x; return x } show(f(1, 2))
//@ li-1
show([[1,2,3,2].lastIndexOf(2), [1,2,3,2].lastIndexOf(2, []), [1,2,3,2].lastIndexOf(2, undefined), [1,2,3,2].lastIndexOf(2, -2), [1,2,3,2].lastIndexOf(2, -9), [1,2,3,2].lastIndexOf(2, 99), [].lastIndexOf(1), [1].lastIndexOf(1, -Infinity), [1].lastIndexOf(1, NaN)])
//@ li-2
function* g() { yield 1; null.x } for (const v of g()) {}
//@ li-3
function* g() { yield 1; null.x } Array.from(g())
//@ li-4
function* g() { yield 1; null.x } const [a, b] = g()
//@ li-5
function* g() { yield 1; null.x } new Map([[1, 1]]).forEach(() => [...g()])
//@ box-1
show([typeof Object(5), Object(5) + 1, Object('ab').length, Object('ab')[1], Object(true) instanceof Boolean, String(Object('x'))])
//@ box-2
show([typeof new Number(5), new Number(5) + 1, new String('ab').length, JSON.stringify([new String('q'), new Number(2), new Boolean(false)])])
//@ box-3
const s = Symbol('q'); const b = Object(s); show([typeof b, b instanceof Symbol, b.description, b.toString(), b.valueOf() === s, Object.keys(Object('ab'))])
//@ box-4
show([Object(null) instanceof Object, Object(undefined) instanceof Object, Object.getPrototypeOf(Object(1)) === Number.prototype])
//@ sym-1
const s = Symbol('a'); show([typeof s, String(s), s.toString(), s.description, Symbol().description])
//@ sym-2
const s = Symbol.for('k'); show([s === Symbol.for('k'), Symbol.keyFor(s), Symbol.keyFor(Symbol('x'))])
//@ sym-3
const s = Symbol('t'); const o = {[s]: 1, a: 2}; show([Object.keys(o), o[s], JSON.stringify(o), Object.getOwnPropertySymbols(o).length])
//@ sym-4
show([typeof Symbol.iterator, String(Symbol.iterator), Symbol.iterator in [], typeof [][Symbol.iterator]])
//@ sym-5
show('' + Symbol('x'))
//@ sym-6
show(Symbol('x') + 1)
//@ sym-7
show(`${Symbol('x')}`)
//@ sym-8
show(new Symbol())
//@ sym-9
const it = 'ab'[Symbol.iterator](); show([it.next(), it.next(), it.next()])
//@ sym-10
const m = new Map([[1,2]]); show([...m[Symbol.iterator]()])
//@ sym-11
show([Symbol('a') == Symbol('a'), Object(Symbol('q')) instanceof Symbol])
//@ sym-12
const s = Symbol('z'); const o = {}; o[s] = 5; const ks = []; for (const k in o) ks.push(k); show([ks, Object.entries(o)])
//@ sym-13
show(Symbol.prototype.toString.call(1))
//@ sym-14
show(JSON.stringify({a: Symbol('x'), b: [Symbol('y')]}))
//@ sym2-1
show(Symbol('x'))
//@ sym2-2
console.log(Symbol('x'), [Symbol()], {k: Symbol.iterator}); show(1)
//@ sym2-3
const o = {[Symbol.toStringTag]: 'Foo'}; show(String(o))
//@ sym2-4
// quickjs-ng has no Symbol.metadata, which djs and the decorators proposal define.
show(Object.getOwnPropertyNames(Symbol).filter((k) => k !== 'metadata'))
//@ sym2-5
const s = Symbol('a'); const o = {}; Object.defineProperty(o, s, {value: 1}); show([o[s], Reflect === undefined])
//@ obj-1
const o = Object.freeze({ a: 1 }); o.a = 2
//@ obj-2
const o = Object.freeze({ a: 1 }); o.b = 2
//@ obj-3
const o = Object.freeze({ a: 1 }); delete o.a
//@ obj-4
const o = Object.seal({ a: 1 }); o.a = 2; show([o.a, Object.isSealed(o), Object.isFrozen(o), Object.isExtensible(o)]); delete o.a
//@ obj-5
const o = Object.preventExtensions({ a: 1 }); o.a = 2; delete o.a; show([o, Object.isExtensible(o), Object.isSealed(o)]); o.b = 1
//@ obj-6
const o = {}; Object.defineProperty(o, 'x', { value: 1 }); show(Object.getOwnPropertyDescriptor(o, 'x')); Object.defineProperty(o, 'x', { value: 2 })
//@ obj-7
const o = {}; Object.defineProperty(o, 'x', { value: 1 }); delete o.x
//@ obj-8
const o = {}; Object.defineProperty(o, 'x', { value: 1, writable: true }); o.x = 5; Object.defineProperty(o, 'x', { value: 6 }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x')])
//@ obj-9
const a = Object.freeze([1, 2]); a[0] = 5
//@ obj-10
const a = Object.freeze([1, 2]); a.push(3)
//@ obj-11
const a = Object.seal([1, 2]); a[0] = 5; show(a); a[2] = 1
//@ obj-12
show([Object.getOwnPropertyDescriptor(Symbol, 'iterator'), Object.getOwnPropertyDescriptor(function f() {}, 'prototype'), Object.getOwnPropertyDescriptor(class {}, 'prototype'), Object.getOwnPropertyDescriptor(Math, 'PI')])
//@ obj-13
const p = {}; const o = Object.setPrototypeOf({}, p); show([Object.getPrototypeOf(o) === p, p.isPrototypeOf(o), o.propertyIsEnumerable('x'), ({ x: 1 }).propertyIsEnumerable('x')]); Object.setPrototypeOf(p, o)
//@ obj-14
show([Object.getOwnPropertyNames(Reflect), Reflect.ownKeys({ a: 1, [Symbol.iterator]: 2 }).length, Reflect.has({ a: 1 }, 'a'), Reflect.get({ get x() { return 3 } }, 'x'), Reflect.apply(Math.max, null, [1, 5])])
//@ obj-15
class A { constructor(x) { this.x = x } } show([Reflect.construct(A, [4]).x, Reflect.getPrototypeOf([]) === Array.prototype, Reflect.defineProperty({}, 'a', { value: 1 }), Reflect.deleteProperty(Object.freeze({ a: 1 }), 'a'), Reflect.set(Object.freeze({}), 'a', 1)])
//@ obj-16
Reflect.get(1, 'a')
//@ obj-17
show(Object.getOwnPropertyDescriptors({ a: 1, get b() { return 2 } }))
//@ obj-18
const o = Object.defineProperties({}, { a: { value: 1, enumerable: true }, b: { get() { return 2 } } }); show([o, o.b])
//@ obj-19
show(Object.groupBy([1, 2, 3, 4], (x) => (x % 2 ? 'odd' : 'even')))
//@ obj-20
show([...Map.groupBy([1, 2, 3], (x) => x > 1)])
//@ obj-21
show(String(Reflect))
//@ obj2-1
const a = Object.freeze([1, 2]); a.pop()
//@ obj2-2
const a = Object.freeze([1, 2]); a.length = 0
//@ obj2-3
const a = Object.seal([1, 2]); a.pop()
//@ obj2-4
const a = Object.preventExtensions([1, 2]); a.pop(); show(a); a.push(1)
//@ obj2-5
const a = Object.freeze([3, 1]); a.sort()
//@ obj2-6
const a = Object.freeze([3, 1]); show([a.slice(), a.map((x) => x), a.concat([1]), Object.isFrozen(a), Object.isFrozen([])])
//@ obj2-7
const o = {}; Object.defineProperty(o, 'g', { get() { return 1 }, configurable: false }); Object.defineProperty(o, 'g', { get() { return 2 } })
//@ obj2-8
const o = {}; Object.defineProperty(o, 'g', { get() { return 1 } }); o.g = 5
//@ obj2-9
const o = { get x() { return 1 } }; Object.defineProperty(o, 'x', { value: 2 }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x')])
//@ obj2-10
const o = { x: 1 }; Object.defineProperty(o, 'x', { get() { return 9 } }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x').set])
//@ obj2-11
Object.defineProperty({}, 'x', { get: 1 })
//@ obj2-12
Object.defineProperty({}, 'x', { get() {}, value: 1 })
//@ obj2-13
Object.defineProperty(1, 'x', {})
//@ obj2-14
show(Object.getOwnPropertyDescriptor([1, 2], 'length'))
//@ obj2-15
show(Object.getOwnPropertyDescriptor(function f(a, b) {}, 'length'))
//@ obj2-16
show(Object.getOwnPropertyDescriptor(Object('ab'), '0'))
//@ obj2-17
'use strict'; const o = Object.freeze({ n: { m: 1 } }); o.n.m = 2; show(o)
//@ obj2-18
class A { static x = 1 } Object.freeze(A); A.x = 2
//@ obj2-19
const o = Object.freeze({}); show([Object.isFrozen(o), Object.isSealed(o), Object.isExtensible(o), Object.isFrozen(1), Object.isExtensible(1)])
//@ more-98
new WeakMap().set(1, 2)
//@ more-99
new WeakSet().add('x')
//@ more-100
WeakMap()
//@ more-101
show([WeakMap.length, WeakMap.name, Object.getOwnPropertyNames(WeakMap.prototype), Object.getOwnPropertyNames(WeakSet.prototype), String(WeakMap), String(WeakMap.prototype.get)])
//@ more-102
WeakMap.prototype.get.call(new Map(), {})
//@ more-103
const k = {}; const w = new WeakMap([[k, 1]]); show([w.get(k), w.get(1), w.has(1), w.delete(1), w.set(k, 2) === w, Object.prototype.toString.call(w)])
//@ more-104
show([typeof FinalizationRegistry, Object.getOwnPropertyNames(WeakRef.prototype)])
//@ more-105
const d = new Date(0); d.setUTCFullYear(2020); d.setUTCHours(5, 6); show([d.toISOString(), d.setUTCDate(3), d.setMonth(13), d.toISOString(), new Date(NaN).setHours(1), new Date(NaN).setFullYear(2000), Date.prototype.setHours.length])
//@ more-106
show([new Date(0).toLocaleString(), new Date(0).toLocaleDateString(), new Date(0).toLocaleTimeString()])
//@ more-107
show([String.raw`a\n${1}b`, String.raw({ raw: ['x', 'y'] }, 1, 2), String.raw.length])
//@ more-108
show([new Date(Date.UTC(2020, 4, 6, 5, 7, 9)).toLocaleString(), new Date(Date.UTC(2020, 11, 16, 13, 0, 0)).toLocaleString(), new Date(NaN).toLocaleString(), new Date(NaN).toLocaleDateString(), Date.prototype.toLocaleString.length, new Date(Date.UTC(-5, 0, 1)).toLocaleDateString(), new Date(Date.UTC(12000, 0, 1)).toLocaleDateString()])
//@ more-109
show(Object.getOwnPropertyNames(Date.prototype))
//@ more-110
show([Date.prototype.toLocaleString.name, Date.prototype.toGMTString === Date.prototype.toUTCString, new Date(0).getYear(), new Date(0).setYear(5), new Date(NaN).setYear(2001), Date.prototype.setYear.length])
//@ more-111
const d = Object.getOwnPropertyDescriptor(Map.prototype, 'size'); show([new Map([[1, 2]]).size, new Set([1, 2]).size, d.get.name, d.set, d.enumerable, d.configurable, String(d.get), d.get.length])
//@ more-112
Object.getOwnPropertyDescriptor(Map.prototype, 'size').get.call({})
//@ more-113
Map.prototype.get.call({})
//@ more-114
new Map().size = 5
//@ more-115
const m = new Map(); m.size = 5
//@ more-116
show(Object.keys(new Map()))
//@ more-117
class M extends Map {}; show(new M([[1, 1]]).size)
//@ more-118
const o = {}; const p = { a: 1 }; o.__proto__ = p; show([o.a, o.__proto__ === p, ({}).__proto__ === Object.prototype, Object.create(null).__proto__])
//@ more-119
const d = Object.getOwnPropertyDescriptor(Object.prototype, '__proto__'); show([d.get.name, d.set.name, d.enumerable, d.configurable, String(d.get)])
//@ more-120
const o = {}; o.__defineGetter__('x', () => 5); o.__defineSetter__('y', function (v) { this.z = v }); o.y = 3; show([o.x, o.z, typeof o.__lookupGetter__('x'), o.__lookupSetter__('x'), Object.prototype.__defineGetter__.length])
//@ more-121
const o = {}; o.__proto__ = 5; show(Object.getPrototypeOf(o) === Object.prototype)
//@ more-122
Object.prototype.__proto__ = {}
//@ more-123
const o = Object.preventExtensions({}); o.__proto__ = {}
//@ more-124
show(Object.keys(JSON.parse('{"__proto__": 1}')))
//@ more-125
const a = []; a.__proto__ = null; show(Array.isArray(a))
//@ more-126
show(String.raw`a\n${1}b`)
//@ more-127
const t = (s, ...v) => [s, s.raw, v]; show(t`x${1}y${2}`)
//@ more-128
const d = new Date(0); d.setUTCFullYear(2020); d.setUTCHours(5, 6); show([d.toISOString(), d.setUTCDate(3)])
//@ more-129
const w = new WeakMap(); const k = {}; w.set(k, 1); show([w.get(k), w.has({}), w.delete(k), w.has(k)])
//@ more-130
const s = new WeakSet(); const k = {}; s.add(k); show([s.has(k), Object.prototype.toString.call(s)])
//@ more-131
show([new Map([[1, 2]]).size, Object.getOwnPropertyDescriptor(Map.prototype, 'size').get.name])
//@ more-132
show([[1, 2, 3].values().map(x => x * 2).toArray(), typeof Iterator])
//@ more-133
show(Object.getOwnPropertyNames(new Map().entries().__proto__))
//@ more-134
const o = { __proto__: { a: 1 } }; show([o.a, Object.getPrototypeOf(o) !== Object.prototype])
//@ more-135
show([1,2].includes(2), new Date(2020, 0, 1).getTimezoneOffset())
//@ more-136
label: for (const x of [1, 2]) { for (const y of [3]) { if (x) continue label } } show(1)
//@ more-137
show([..."ab"].entries().next())
//@ more-138
class A { static #x = 1; static get x() { return A.#x } #m() { return 2 } m() { return this.#m() } static { this.y = 3 } } show([A.x, new A().m(), A.y])
//@ more-139
show([0.1 + 0.2, (1234.5678).toFixed(2), (255).toString(16), Number('0x10'), parseInt('08'), (1e21).toString()])
//@ more-140
show('a-b_c'.replace(/[-_](.)/g, (m, c) => c.toUpperCase()))
//@ more-141
show([..."a1b2".matchAll(/\d/g)].map(m => m.index))
//@ more-142
show((1234567.891).toLocaleString())
//@ more-143
show(new Date(0).toLocaleDateString())
//@ more-144
show(Object.entries({b:1,a:2}).sort(([a],[b]) => a.localeCompare(b)))
//@ names-145
const o = { [Symbol.iterator]() {}, ['a' + 1]() {}, get ['g']() { return 1 }, [Symbol()]() {} }; show([o[Symbol.iterator].name, o.a1.name, Object.getOwnPropertyDescriptor(o, 'g').get.name, Object.getOwnPropertySymbols(o).map(s => o[s].name)])
//@ names-146
class C { static [Symbol.hasInstance]() {} ['m' + 2]() {} } show([C[Symbol.hasInstance].name, new C().m2.name, Object.getOwnPropertyDescriptor(new C().m2, 'name')])
//@ names-147
const o = { ['x']() { throw new Error('e') } }; o.x()
//@ names-148
function f() { throw new Error('e') } Object.defineProperty(f, 'name', { value: 'renamed' }); f()
//@ names-149
const g = function () { throw new Error('e') }; Object.defineProperty(g, 'name', { value: 7 }); g()
//@ proto-150
show([Array.prototype.length, Object.getOwnPropertyNames(Array.prototype).slice(0, 3), String.prototype.length, Array.isArray(Array.prototype), Object.prototype.toString.call(String.prototype), String(String.prototype), Object.getOwnPropertyNames(String.prototype).slice(0, 2)])
//@ proto-151
const a = [1]; a.x = 2; show([Object.getOwnPropertyNames(a), Object.keys(a), Reflect.ownKeys(Object.assign(new String('hi'), { y: 1 }))])
//@ proto-152
show([Object.prototype.toString.call(new Number(1)), Object.prototype.toString.call(new Boolean(false)), Object.prototype.toString.call(Object(Symbol())), Object.prototype.toString.call(Number.prototype), Object.prototype.toString.call(Boolean.prototype)])
//@ proto-153
show([Number.prototype.valueOf(), Boolean.prototype.valueOf(), String(Boolean.prototype), Number.prototype.toFixed(1), `${Number.prototype}`, Number.prototype + 1, new Boolean(true).valueOf(), String(new Boolean(false))])
//@ proto-154
show([String.prototype[0], 'length' in String.prototype, Object.keys(Array.prototype), JSON.stringify(Array.prototype), Array.prototype.concat([1])])
//@ proto-155
function f(a, b) {} class C { #p = 1; static has(o) { return #p in o } } show(['name' in f, 'length' in f, 'prototype' in f, 'length' in Object.create([]), '0' in new String('a'), '1' in new String('a'), 'length' in new String(''), '#p' in new C(), C.has(new C()), C.has({}), 'prototype' in (() => {})])
//@ proto-156
class C { #m() {} static t(o) { return #m in o && !(#m in {}) } } show(C.t(new C()))
//@ proto-157
class C { #p; static t(o) { return #p in o } } C.t(1)
//@ object-copy-symbols
const s = Symbol('s'); const h = Symbol('h')
const a = { x: 1, [s]: 7 }
Object.defineProperty(a, h, { value: 9, enumerable: false })
const { x, ...rest } = a
const spread = { ...a }
const assigned = Object.assign({}, a)
const g = { get [s]() { return 8 } }
text(JSON.stringify([spread[s], assigned[s], rest[s], h in spread, h in assigned, ({ ...g })[s], Object.assign({}, g)[s], Object.getOwnPropertySymbols(spread).length]))
//@ delete-fixed-virtual
const out = []; for (const [n, f] of [['array length', () => { const a = [1]; delete a.length }], ['string length', () => { delete new String('ab').length }], ['string index', () => { delete new String('ab')[0] }], ['string past end', () => { delete new String('ab')[5] }], ['function prototype', () => { function f() {} delete f.prototype }], ['function name', () => { function g() {} delete g.name }], ['sealed element', () => { delete Object.seal([1])[0] }]]) { try { f(); out.push(n + ' ok') } catch (e) { out.push(n + ' ' + e.name) } }
text(out.join(', '))
//@ weak-churn
const wm = new WeakMap(); const ws = new WeakSet(); let n = 0
for (let i = 0; i < 200000; i++) { const k = { i }; wm.set(k, { payload: [i, i, i] }); ws.add(k); if (wm.has(k) && ws.has(k)) n++ }
for (let i = 0; i < 200000; i++) { const k = {}; wm.set(k, { k, back: [k, i] }) }
text(String(n))
//@ weak-ephemeron-chains
const wm = new WeakMap(); const forward = []; const backward = []
for (let i = 0; i <= 3000; i++) { forward.push({}); backward.push({}) }
for (let i = 0; i < 3000; i++) wm.set(forward[i], { next: forward[i + 1], i })
for (let i = 2999; i >= 0; i--) wm.set(backward[i], { next: backward[i + 1], i })
const heads = [forward[0], backward[0]]; forward.length = 0; backward.length = 0
let junk = 0; for (let i = 0; i < 300000; i++) junk += [i, { i }].length
const walk = (k) => { let n = 0; while (wm.has(k)) { const v = wm.get(k); if (v.i !== n) return -1; n++; k = v.next } return n }
text([walk(heads[0]), walk(heads[1])].join())
//@ weak-delete-and-collect
const wm = new WeakMap(); const ws = new WeakSet(); const keys = []
for (let i = 0; i < 64; i++) { const k = { i }; keys.push(k); wm.set(k, i); ws.add(k) }
for (let i = 0; i < 64; i += 2) { wm.delete(keys[i]); ws.delete(keys[i]) }
for (let i = 0; i < 1000; i++) wm.set({}, i)
let junk = 0; for (let i = 0; i < 300000; i++) junk += [i, { i }].length
for (let i = 0; i < 64; i += 4) wm.set(keys[i], -i)
const out = keys.map((k, i) => (wm.has(k) ? wm.get(k) : 'x') + (ws.has(k) ? '+' : '-'))
text(out.join(' '))
//@ array-shrink-releases
const big = (i) => ({ i, payload: [i, i, i, i, i, i, i, i] })
const holders = []
for (let r = 0; r < 12; r++) {
  const a = []
  for (let i = 0; i < 30000; i++) a.push(big(i))
  if (r % 4 === 0) a.length = 1
  else if (r % 4 === 1) while (a.length > 1) a.pop()
  else if (r % 4 === 2) a.splice(1)
  else while (a.length > 1) a.shift()
  holders.push(a)
}
const sparse = [1, 2, 3]; sparse.length = 1; sparse.length = 3
text([holders.map((a) => a.length + ':' + a[0].i).join(' '), 1 in sparse, sparse[2]].join())
//@ map-churn
const m = new Map(); const s = new Set(); let n = 0
for (let i = 0; i < 3000000; i++) { m.set(i, i); m.delete(i - 8); s.add(i); s.delete(i - 8) }
for (const [k] of m) n += k
text(m.size + ' ' + s.size + ' ' + n)
//@ collection-iterate-across-compaction
const churn = () => { let junk = 0; for (let i = 0; i < 300000; i++) junk += [i, { i }].length; return junk }
const m = new Map(); const s = new Set()
for (let i = 0; i < 200; i++) { m.set(i, 'v' + i); s.add(i) }
const it = m.entries(); const keys = s.keys(); const out = []
for (let i = 0; i < 50; i++) out.push(it.next().value[0], keys.next().value)
function* walk(c) { for (const x of c) yield x }
const g = walk(m); const h = walk(s)
for (let i = 0; i < 70; i++) { g.next(); h.next() }
for (let i = 0; i < 200; i++) if (i % 5 !== 0 && i !== 120) { m.delete(i); s.delete(i) }
churn()
m.set(500, 'late'); s.add(500)
out.push('|', it.next().value[0], keys.next().value, g.next().value[0], h.next().value)
let rest = []; for (let r = it.next(); !r.done; r = it.next()) rest.push(r.value[0])
out.push('|', rest.join(' '))
rest = []; for (let r = g.next(); !r.done; r = g.next()) rest.push(r.value[0])
out.push('|', rest.join(' '))
const c = new Map(); for (let i = 0; i < 40; i++) c.set(i, i)
const ci = c.keys(); ci.next(); c.clear(); churn(); c.set('a', 1); c.set('b', 2)
out.push('|', [...ci].join(' '), c.size)
const d = new Set(); for (let i = 0; i < 40; i++) d.add(i)
let seen = []; for (const x of d) { seen.push(x); if (x === 3) { for (let i = 0; i < 40; i++) if (i !== 39) d.delete(i); churn(); d.add('z') } }
out.push('|', seen.join(' '))
text(out.join(' '))
//@ realm-pollute
// A cell that changes the realm, which the next cell in the same process must not see.
globalThis.leaked = 1
Array.prototype.leaked = 2
Object.defineProperty(Object.prototype, 'trap', { get() { return 3 }, configurable: true })
Math.max = () => 4
Symbol.for('leaked')
delete Array.prototype.flat
Object.freeze(Promise.prototype)
text([typeof leaked, [].leaked, ({}).trap, Math.max(1, 2), typeof [].flat].join())
//@ realm-fresh
// Each cell starts from the realm image, whatever the cell before it changed.
const fresh = [typeof globalThis.leaked, [].leaked, ({}).trap, Math.max(1, 2), typeof [].flat]
text([...fresh, Object.isFrozen(Promise.prototype), 'leaked' in Array.prototype].join())
//@ numeric-property-shift
//= 1000,1065,tag,alias,symbol,,1001,1065,9,1001,1065
const s = Symbol('1')
const obj = { name: 'tag', '01': 'alias', [s]: 'symbol' }
for (let i = 0; i < 66; i++) obj[i] = 1000 + i
const values = [obj[0], obj[65], obj.name, obj['01'], obj[s]]
delete obj[0]
values.push(obj[0], obj[1], obj[65])
obj[0] = 9
text([...values, obj[0], obj[1], obj[65]].join())
//@ collection-adder-close
//= get,next,set,return,original,true,true,false
const log = []
class Derived extends Map {
  get set() {
    log.push('get')
    return () => { log.push('set'); throw 'original' }
  }
}
function* pairs() {
  try { log.push('next'); yield [1, 2]; log.push('extra') }
  finally { log.push('return'); throw 'close' }
}
try { new Derived(pairs()) } catch (e) { log.push(e) }
const it = new Map().keys()
it.next()
try { it.next.call(new Set().values()) } catch (e) { log.push(e instanceof TypeError) }
const registry = new FinalizationRegistry(() => {})
const token = {}
registry.register({}, 1, token)
registry.register({}, 2, token)
log.push(registry.unregister(token), registry.unregister(token))
text(log.join())
