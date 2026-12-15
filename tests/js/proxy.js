const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ proxy-1
const log = []; const p = new Proxy({ a: 1 }, { set(t, k, v) { log.push('set ' + k); t[k] = v * 2; return true } }); p.b = 2; show([log, p.b])
//@ proxy-2
const p = new Proxy({}, { has(t, k) { return k === 'x' } }); show(['x' in p, 'y' in p])
//@ proxy-3
const p = new Proxy({ a: 1, b: 2 }, { ownKeys() { return ['b'] }, getOwnPropertyDescriptor(t, k) { return { value: t[k], enumerable: true, configurable: true } } }); show([Object.keys(p), JSON.stringify(p)])
//@ proxy-4
const p = new Proxy(function () { return 1 }, { apply(t, self, args) { return args.length } }); show(p(1, 2, 3))
//@ proxy-5
const p = new Proxy({}, { deleteProperty(t, k) { return k !== 'x' } }); show([delete p.y])
//@ proxy-6
const p = new Proxy(class {}, { construct(t, args) { return { n: args.length } } }); show(new p(1, 2))
//@ proxy-7
const p = new Proxy({}, { get: (t, k) => k }); show([p.foo, p[1]])
//@ proxy-8
const p = new Proxy([1, 2, 3], {}); show([p.length, p[1], Array.isArray(p), JSON.stringify(p)])
//@ proxy-9
const p = new Proxy({ a: 1 }, {}); p.b = 2; show([p.b, Object.keys(p), 'a' in p])
//@ proxy-10
const p = new Proxy({}, { defineProperty(t, k, d) { return Reflect.defineProperty(t, k, { ...d, value: 9 }) } }); p.z = 1; show(p.z)
//@ proxy-11
const p = new Proxy({}, { getPrototypeOf() { return Array.prototype } }); show(p instanceof Array)
//@ proxy-12
const p = new Proxy({ x: 1 }, { get(t, k, r) { return Reflect.get(t, k, r) + 1 } }); show(p.x)
//@ proxy-13
class A { static [Symbol.hasInstance](v) { return v === 1 } } show([1 instanceof A, 2 instanceof A])
//@ proxy-14
show([typeof Function.prototype[Symbol.hasInstance], Function.prototype[Symbol.hasInstance].call(Array, [])])
//@ proxy-15
const B = function () {}.bind(); show([{} instanceof B])
//@ proxy-16
function F() {} const b = F.bind(null); show([new F() instanceof b])
//@ proxy-17
function f() { return Array.prototype.slice.call(arguments) } function g() { return f.apply(null, arguments) } show(g(1, 2, 3))
//@ proxy-18
function f(a, b) { return a + b } show(f.apply(null, { length: 2, 0: 1, 1: 2 }))
//@ proxy-19
function f(a, b) { return [a, b] } show(Reflect.apply(f, null, { length: 1, 0: 'x' }))
//@ proxy-20
function f() { return arguments.length } show(f.apply(null, undefined))
//@ proxy-21
function f() {} f.apply(null, 1)
//@ proxy-22
const { proxy, revoke } = Proxy.revocable({ a: 1 }, {}); show(proxy.a); revoke(); proxy.a
//@ proxy-23
show([Object.getOwnPropertyNames(Proxy), Proxy.revocable.length])
//@ proxy-24
const r = Proxy.revocable({}, {}); show([Object.keys(r), typeof r.revoke, r.revoke.name, r.revoke.length, r.revoke(), r.revoke()])
//@ proxy-25
const r = Proxy.revocable(function () {}, {}); r.revoke(); show(typeof r.proxy); r.proxy()
//@ proxy-26
const r = Proxy.revocable([], {}); r.revoke(); Array.isArray(r.proxy)
//@ proxy-27
const p = new Proxy({}, { get() { return 1 } }); show([typeof p, Object.prototype.toString.call(p), String(Object.keys(p))])
//@ proxy-28
const p = new Proxy(function f() {}, {}); show([typeof p, Object.prototype.toString.call(p), p.name, p.length])
//@ proxy-29
const t = {}; Object.defineProperty(t, 'x', { value: 1 }); const p = new Proxy(t, { get() { return 2 } }); p.x
//@ proxy-30
const t = {}; Object.defineProperty(t, 'x', { value: 1 }); const p = new Proxy(t, { has() { return false } }); 'x' in p
//@ proxy-31
const p = new Proxy({}, { ownKeys() { return ['a', 'a'] } }); Object.keys(p)
//@ proxy-32
const p = new Proxy({}, { ownKeys() { return [1] } }); Object.keys(p)
//@ proxy-33
const p = new Proxy({}, { ownKeys() { return 1 } }); Object.keys(p)
//@ proxy-34
const t = Object.preventExtensions({ a: 1 }); const p = new Proxy(t, { ownKeys() { return [] } }); Object.keys(p)
//@ proxy-35
const p = new Proxy({}, { getPrototypeOf() { return 1 } }); Object.getPrototypeOf(p)
//@ proxy-36
const p = new Proxy({}, { set() { return false } }); p.x = 1
//@ proxy-37
const p = new Proxy({}, { set() { return false } }); show(Reflect.set(p, 'x', 1))
//@ proxy-38
const p = new Proxy({}, { defineProperty() { return false } }); Object.defineProperty(p, 'x', { value: 1 })
//@ proxy-39
const p = new Proxy({}, { deleteProperty() { return false } }); delete p.x
//@ proxy-40
const p = new Proxy({}, { preventExtensions() { return true } }); Object.preventExtensions(p)
//@ proxy-41
const p = new Proxy({}, { isExtensible() { return false } }); Object.isExtensible(p)
//@ proxy-42
const p = new Proxy({}, { getOwnPropertyDescriptor() { return 1 } }); Object.getOwnPropertyDescriptor(p, 'x')
//@ proxy-43
const p = new Proxy({ a: 1, b: 2 }, {}); const out = []; for (const k in p) out.push(k); show(out)
//@ proxy-44
const p = new Proxy([1, 2, 3], {}); show([[...p], Array.from(p), Math.max(...p)])
//@ proxy-45
const p = new Proxy({ a: 1 }, {}); show({ ...p, b: 2 })
//@ proxy-46
const p = new Proxy({ x: 1, y: 2 }, {}); const { x, ...rest } = p; show([x, rest])
//@ proxy-47
const log = []; const p = new Proxy({}, new Proxy({}, { get(t, k) { log.push(k); return undefined } })); p.a; p.b = 1; 'c' in p; delete p.d; Object.keys(p); show(log)
//@ proxy-48
const o = Object.create(new Proxy({}, { get(t, k, r) { return k === 'z' ? r : undefined } })); show(o.z === o)
//@ proxy-49
const o = Object.create(new Proxy({}, { set(t, k, v, r) { r.seen = k; return true } })); o.q = 1; show([o.seen, Object.keys(o)])
//@ proxy-50
const o = Object.create(new Proxy({ h: 1 }, {})); show(['h' in o, o.h])
//@ proxy-51
const target = { get v() { return this } }; const p = new Proxy(target, {}); show(p.v === p)
//@ proxy-52
show([Reflect.get({ get x() { return this.y } }, 'x', { y: 5 }), Reflect.set({ set x(v) { this.y = v } }, 'x', 3, Object.prototype) && Object.prototype.y])
//@ proxy-53
const o = Object.freeze({ a: 1 }); show([Reflect.set(o, 'a', 2), Reflect.set(o, 'b', 1), Reflect.defineProperty(o, 'c', { value: 1 })])
//@ proxy-54
const p = new Proxy({ a: 1 }, {}); Object.freeze(p); show([Object.isFrozen(p), Object.isSealed(p), Object.isExtensible(p)])
//@ proxy-55
const p = new Proxy({ a: 1 }, {}); show([p.hasOwnProperty('a'), Object.hasOwn(p, 'b'), p.propertyIsEnumerable('a'), Object.prototype.isPrototypeOf.call(Object.prototype, p)])
//@ proxy-56
const p = new Proxy({ a: [1, { b: 2 }] }, {}); show(JSON.stringify(p))
//@ proxy-57
const p = new Proxy({}, { get(t, k) { if (k === 'toJSON') return undefined; return k } }); show(JSON.stringify({ p }))
//@ proxy-58
const P = new Proxy(class A { constructor(x) { this.x = x } }, {}); const a = new P(3); show([a.x, a instanceof P])
//@ proxy-59
const f = new Proxy(function (a, b) { return this?.k + a + b }, {}); show([f(1, 2), f.call({ k: 1 }, 2, 3), f.apply({ k: 0 }, [4, 5]), [1].map(f, { k: 10 })])
//@ proxy-60
const p = new Proxy({}, { get(t, k) { throw new Error('trap ' + String(k)) } }); p.x
//@ proxy-61
const p = new Proxy({}, 1)
//@ proxy-62
new Proxy({})
//@ proxy-63
Proxy({}, {})
//@ proxy-64
const p = new Proxy({}, { get: 5 }); p.x
//@ proxy-65
show(Reflect.ownKeys(new Proxy({ a: 1, [Symbol.iterator]: 1 }, {})).map(String))
//@ proxy-66
const p = new Proxy({}, {}); Object.setPrototypeOf(p, Array.prototype); show(p instanceof Array)
//@ proxy-67
const p = new Proxy({ a: 1 }, { has(t, k) { return true } }); show(['zz' in p, Reflect.has(p, 'q')])
//@ proxy-68
const handler = { get(t, k, r) { return k === 'then' ? undefined : Reflect.get(t, k, r) } }; const p = new Proxy({ v: 7 }, handler); show(await Promise.resolve(p).then((x) => x.v))
//@ proxy-69
const s = Symbol('s'); const o = { a: 1, [s]: 2, get g() { return 3 } }; const { a, ...r } = o; show([a, r.g, r[s], Object.keys(r)])
//@ proxy-70
const o = { 1: 'x', b: 2 }; const k = 1; const { [k]: one, ...r } = o; show([one, r])
//@ proxy-71
const p = new Proxy({ a: 1, b: 2, c: 3 }, {}); const { a, b, ...r } = p; show(r)
//@ proxy-72
const s = Symbol('s'); show({ ...{ [s]: 1, get x() { return 2 } } }[s])
//@ proxy-73
const log = []; const t = { get then() { log.push('get'); return (res) => res(5) } }; Promise.resolve(t).then((v) => log.push(v)); Promise.resolve().then(() => log.push('a')).then(() => log.push('b')).then(() => log.push('c')).then(() => show(log))
//@ proxy-74
const t = { get then() { throw new Error('boom') } }; Promise.resolve(t).catch((e) => show(e.message))
//@ proxy-75
const t = { get then() { return 5 } }; Promise.resolve(t).then((v) => show(v === t))
//@ proxy-76
const p = new Proxy(['a', 'b'], {}); show([[...p.keys()], [...p.entries()], [...Array.prototype.values.call(p)]])
//@ proxy-77
const f = function g() {}; const h = function () {}; const o = { m: function n() {} }; show([f.name, h.name, o.m.name, (function q() {}).name, (async function r() {}).name, (function* s() {}).name])
//@ proxy-78
const f = function g() { return typeof g }; show([f(), f.name])
//@ proxy-79
async function main() { const t = new Proxy({}, { get(o, k) { return k === 'then' ? (r) => r(9) : undefined } }); return await t } main().then(show)
//@ proxy-80
const p = new Proxy({}, { get(t, k) { if (k === 'then') throw new TypeError('no then'); } }); Promise.resolve(p).catch((e) => show(e.message))
//@ proxy-81
const f = function g() { return typeof g }; show([f(), f.name, typeof g])
//@ proxy-82
const fact = function f(n) { return n <= 1 ? 1 : n * f(n - 1) }; show(fact(5))
//@ proxy-83
const f = function g() { g = 1 }; f()
//@ proxy-84
const f = function g() { let g = 2; return g }; show(f())
//@ proxy-85
const f = function g(g) { return g }; show(f(3))
//@ proxy-86
const f = async function g() { return typeof g }; f().then(show)
//@ proxy-87
const f = function* g() { yield typeof g }; show([...f()])
//@ proxy-88
const g = 'outer'; const f = function g() { return () => g }; show(f()() === f)
//@ proxy-89
const f = function g() { var g = 4; return g }; show(f())
//@ proxy-90
Object.prototype.apply = function (t, self, args) { return 'trap ' + args[0].i }; const inner = new Proxy(function () { return 'target' }, { apply: () => 'inner' }); const outer = new Proxy(inner, Object.create(null)); show([await tools.echo({ i: 1 }), outer(), typeof tools.echo, tools === sandbox])
//@ proxy-91
const wrap = (n) => { let f = () => 1; for (let i = 0; i < n; i++) f = new Proxy(f, {}); return f }; show([wrap(63)(), wrap(64)(), wrap(65)()])
