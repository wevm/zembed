const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ props-1
const o = Object.freeze({ a: 1 }); o.a = 2
//@ props-2
const o = Object.freeze({ a: 1 }); o.b = 2
//@ props-3
const o = Object.freeze({ a: 1 }); delete o.a
//@ props-4
const o = Object.seal({ a: 1 }); o.a = 2; show([o.a, Object.isSealed(o), Object.isFrozen(o), Object.isExtensible(o)]); delete o.a
//@ props-5
const o = Object.preventExtensions({ a: 1 }); o.a = 2; delete o.a; show([o, Object.isExtensible(o), Object.isSealed(o)]); o.b = 1
//@ props-6
const o = {}; Object.defineProperty(o, 'x', { value: 1 }); show(Object.getOwnPropertyDescriptor(o, 'x')); Object.defineProperty(o, 'x', { value: 2 })
//@ props-7
const o = {}; Object.defineProperty(o, 'x', { value: 1 }); delete o.x
//@ props-8
const o = {}; Object.defineProperty(o, 'x', { value: 1, writable: true }); o.x = 5; Object.defineProperty(o, 'x', { value: 6 }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x')])
//@ props-9
const a = Object.freeze([1, 2]); a[0] = 5
//@ props-10
const a = Object.freeze([1, 2]); a.push(3)
//@ props-11
const a = Object.seal([1, 2]); a[0] = 5; show(a); a[2] = 1
//@ props-12
show([Object.getOwnPropertyDescriptor(Symbol, 'iterator'), Object.getOwnPropertyDescriptor(function f() {}, 'prototype'), Object.getOwnPropertyDescriptor(class {}, 'prototype'), Object.getOwnPropertyDescriptor(Math, 'PI')])
//@ props-13
const p = {}; const o = Object.setPrototypeOf({}, p); show([Object.getPrototypeOf(o) === p, p.isPrototypeOf(o), o.propertyIsEnumerable('x'), ({ x: 1 }).propertyIsEnumerable('x')]); Object.setPrototypeOf(p, o)
//@ props-14
show([Object.getOwnPropertyNames(Reflect), Reflect.ownKeys({ a: 1, [Symbol.iterator]: 2 }).length, Reflect.has({ a: 1 }, 'a'), Reflect.get({ get x() { return 3 } }, 'x'), Reflect.apply(Math.max, null, [1, 5])])
//@ props-15
class A { constructor(x) { this.x = x } } show([Reflect.construct(A, [4]).x, Reflect.getPrototypeOf([]) === Array.prototype, Reflect.defineProperty({}, 'a', { value: 1 }), Reflect.deleteProperty(Object.freeze({ a: 1 }), 'a'), Reflect.set(Object.freeze({}), 'a', 1)])
//@ props-16
Reflect.get(1, 'a')
//@ props-17
show(Object.getOwnPropertyDescriptors({ a: 1, get b() { return 2 } }))
//@ props-18
const o = Object.defineProperties({}, { a: { value: 1, enumerable: true }, b: { get() { return 2 } } }); show([o, o.b])
//@ props-19
show(Object.groupBy([1, 2, 3, 4], (x) => (x % 2 ? 'odd' : 'even')))
//@ props-20
show([...Map.groupBy([1, 2, 3], (x) => x > 1)])
//@ props-21
show(String(Reflect))
//@ props-more-1
const a = Object.freeze([1, 2]); a.pop()
//@ props-more-2
const a = Object.freeze([1, 2]); a.length = 0
//@ props-more-3
const a = Object.seal([1, 2]); a.pop()
//@ props-more-4
const a = Object.preventExtensions([1, 2]); a.pop(); show(a); a.push(1)
//@ props-more-5
const a = Object.freeze([3, 1]); a.sort()
//@ props-more-6
const a = Object.freeze([3, 1]); show([a.slice(), a.map((x) => x), a.concat([1]), Object.isFrozen(a), Object.isFrozen([])])
//@ props-more-7
const o = {}; Object.defineProperty(o, 'g', { get() { return 1 }, configurable: false }); Object.defineProperty(o, 'g', { get() { return 2 } })
//@ props-more-8
const o = {}; Object.defineProperty(o, 'g', { get() { return 1 } }); o.g = 5
//@ props-more-9
const o = { get x() { return 1 } }; Object.defineProperty(o, 'x', { value: 2 }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x')])
//@ props-more-10
const o = { x: 1 }; Object.defineProperty(o, 'x', { get() { return 9 } }); show([o.x, Object.getOwnPropertyDescriptor(o, 'x').set])
//@ props-more-11
Object.defineProperty({}, 'x', { get: 1 })
//@ props-more-12
Object.defineProperty({}, 'x', { get() {}, value: 1 })
//@ props-more-13
Object.defineProperty(1, 'x', {})
//@ props-more-14
show(Object.getOwnPropertyDescriptor([1, 2], 'length'))
//@ props-more-15
show(Object.getOwnPropertyDescriptor(function f(a, b) {}, 'length'))
//@ props-more-16
show(Object.getOwnPropertyDescriptor(Object('ab'), '0'))
//@ props-more-17
'use strict'; const o = Object.freeze({ n: { m: 1 } }); o.n.m = 2; show(o)
//@ props-more-18
class A { static x = 1 } Object.freeze(A); A.x = 2
//@ props-more-19
const o = Object.freeze({}); show([Object.isFrozen(o), Object.isSealed(o), Object.isExtensible(o), Object.isFrozen(1), Object.isExtensible(1)])
//@ accessor-rest-getter
const o = Object.defineProperty({}, 'x', { get: function (...args) { return [7, args.length] } })
let s = 0
for (let i = 0; i < 3000; i++) { const junk = { i, a: [i, i] }; s += o.x[0] }
text(String(s))
//@ accessor-bound
const o = Object.defineProperty({}, 'x', { get: (() => 7).bind(null), set: function (v) { this.y = v }.bind(globalThis) })
o.x = 3
text(String(o.x) + ' ' + globalThis.y)
//@ inherited-readonly
const o = Object.create(Object.freeze({ x: 1 }))
try { o.x = 2; text('no throw ' + o.x) } catch (e) { text(e.name + ' ' + Object.hasOwn(o, 'x')) }
//@ inherited-readonly-messages
const o = Object.create(Object.freeze({ x: 1 }))
const r = []
try { o.x = 2 } catch (e) { r.push(e.message) }
const a = Object.create(Object.freeze([5]))
try { a[0] = 2 } catch (e) { r.push(e.message) }
const q = Object.create(Object.defineProperty({}, 'y', { value: 1 }))
try { q.y = 2 } catch (e) { r.push(e.message) }
try { Object.assign(Object.create(Object.freeze({ z: 1 })), { z: 2 }) } catch (e) { r.push(e.message) }
text(r.join(' | '))
//@ object-create-descriptors
const o = Object.create(null, { x: { value: 7, enumerable: true }, y: { get() { return 8 } }, z: { value: 1, writable: true } })
const p = Object.create({ base: 1 }, { w: { value: 2 } })
let err = ''
try { Object.create({}, { bad: 5 }) } catch (e) { err = e.name }
text(JSON.stringify([o.x, o.y, Object.keys(o), Object.getOwnPropertyDescriptor(o, 'z').writable, p.w, p.base, err, Object.create(Object.prototype, undefined) !== null]))
//@ descriptors-own-proto
const d = Object.getOwnPropertyDescriptors({ ['__proto__']: 7, a: 1 })
text(JSON.stringify([Object.hasOwn(d, '__proto__'), Object.getPrototypeOf(d) === Object.prototype, d['__proto__'].value, Object.keys(d)]))
//@ index-key-fast-paths
{
  const p = (...xs) => show(xs)
  const holey = [1, , 3]
  p(0 in holey, 1 in holey, 2 in holey, 3 in holey, -0 in holey, 1.5 in holey, '1' in holey)
  Array.prototype[1] = 'p'
  p(1 in holey, holey[1])
  delete Array.prototype[1]
  const fixed = (make) => { const a = [1, 2]; a.constructor = { [Symbol.species]: make }; return a }
  const readonlyLength = function () { const r = []; Object.defineProperty(r, 'length', { writable: false }); return r }
  const closed = function () { return Object.preventExtensions([]) }
  const frozen = function () { return Object.freeze([0, 0]) }
  for (const make of [readonlyLength, closed, frozen]) {
    try { p(fixed(make).map((x) => x * 2)) } catch (e) { p(e.name) }
  }
  p([1, 2, 3].map((x) => x * 2), [3, 1, 2].sort(), [1, 2, 3, 4].filter((x) => x % 2))
  p('a' + -0, 'a' + -5, 7 + 'b', 'c' + 2 ** 53, 'c' + (2 ** 53 + 2), 'd' + 1.5, 'é' + 1, '中' + 2, '' + 0, 3 + '')
}
//@ sort-sparse-room
{
  const a = new Array(5000000)
  a[7] = 'b'
  a[4000000] = 'a'
  a.sort()
  show([a.length, a[0], a[1], 2 in a])
}
//@ global-getter
let n = 0; Object.defineProperty(globalThis, 'gx', { get() { n++; return n }, configurable: true }); let s = 0; for (let i = 0; i < 5; i++) s += gx; show([s, n, typeof gx])
//@ global-setter
let n = 0; Object.defineProperty(globalThis, 'gz', { get() { return n }, set(v) { n = v * 2 }, configurable: true }); for (let i = 0; i < 3; i++) gz = i; show([n, gz])
//@ global-delete
globalThis.gy = 1; let s = 0; for (let i = 0; i < 3; i++) s += gy; delete globalThis.gy; show([s, typeof gy]); gy
//@ site-shadow
const call = (x) => x.push(9); const a = [1]; const r = [call(a), call(a)]; a.push = () => 'own'; r.push(call(a)); delete a.push; r.push(call(a)); show(r)
//@ site-proto
const call = (x) => x.push(9); const a = [1]; const r = [call(a), call(a)]; Object.setPrototypeOf(a, { push() { return 'p' } }); r.push(call(a)); show(r)
//@ site-getter
const call = (x) => x.at(0); const a = [5]; const r = [call(a), call(a)]; const at = Array.prototype.at; Object.defineProperty(Array.prototype, 'at', { get() { return () => 'g' }, configurable: true }); r.push(call(a)); Object.defineProperty(Array.prototype, 'at', { value: at, writable: true, configurable: true }); r.push(call(a)); show(r)
//@ site-string
const call = (s) => s.trim(); const r = [call(' a '), call(new String(' b '))]; String.prototype.trim = function () { return 'T' }; r.push(call(' c ')); show(r)
//@ site-moved
const P = { a() { return 'a' }, b() { return 'b' } }; const o = Object.create(P); const call = (x) => x.a(); const r = [call(o), call(o)]; delete P.a; P.a = function () { return 'a2' }; r.push(call(o)); show(r)
//@ sparse-length
const max = 4294967295
const a = new Array(max)
a[max] = 'named'
a[max - 1] = { x: 7 }
a[0] = 1
Object.defineProperty(a, 1000000, { value: 2 })
await tools.wait(1)
show([a.length, a[max - 1].x, Object.getOwnPropertyNames(a), 500 in a])
try { a.length = 0 } catch (e) { show([e.name, a.length, max - 1 in a, a[max]]) }
a.length = max
show([a[0], a[1000000], max - 1 in a])
