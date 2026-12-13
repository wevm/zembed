const p = (...xs) => text(xs.map(String).join(" | "))
//@ ctor-function
function P(x, y) { this.x = x; this.y = y }
P.prototype.sum = function () { return this.x + this.y }
const p = new P(2, 3)
p(p.sum(), p instanceof P, Object.getPrototypeOf(p) === P.prototype, P.prototype.constructor === P)
//@ ctor-return-object
function F() { this.a = 1; return { b: 2 } }
function G() { this.a = 1; return 5 }
p(JSON.stringify(new F()), JSON.stringify(new G()))
//@ ctor-prototype-keys
function F() {}
p(Object.keys(F.prototype).length, typeof F.prototype, F.name, F.length)
//@ ctor-arrow-new
const A = () => 1
new A()
//@ ctor-method-new
const o = { m() {} }
new o.m()
//@ getter-literal
const o = { _v: 2, get v() { return this._v * 10 }, set v(x) { this._v = x } }
o.v = 4
p(o.v, o._v, JSON.stringify(o), Object.keys(o).join())
//@ getter-only-assign
const o = { get v() { return 1 } }
o.v = 2
p(o.v)
//@ getter-throws
const o = { get v() { throw new Error('nope') } }
try { o.v } catch (e) { p(e.message) }
//@ getter-spread
const o = { a: 1, get b() { return 2 } }
p(JSON.stringify({ ...o }), JSON.stringify(Object.assign({}, o)), Object.values(o).join(), JSON.stringify(Object.entries(o)))
//@ define-property-getter
const o = {}
Object.defineProperty(o, 'x', { get() { return 42 }, enumerable: true })
p(o.x, Object.keys(o).join(), JSON.stringify(o))
//@ class-basic
class A {
  constructor(n) { this.n = n }
  inc() { this.n++; return this }
  get double() { return this.n * 2 }
  static make() { return new A(10) }
}
const a = A.make().inc()
p(a.n, a.double, typeof A, Object.keys(a).join(), Object.getOwnPropertyNames(A.prototype).join())
//@ class-call-without-new
class A {}
A()
//@ class-extends
class Animal {
  constructor(name) { this.name = name }
  speak() { return `${this.name} makes a sound` }
}
class Dog extends Animal {
  constructor(name) { super(name); this.kind = 'dog' }
  speak() { return super.speak() + ' (woof)' }
}
const d = new Dog('rex')
p(d.speak(), d instanceof Dog, d instanceof Animal, d.kind, Object.getPrototypeOf(Dog) === Animal)
//@ class-default-ctor
class A { constructor(x) { this.x = x } }
class B extends A {}
p(new B(7).x)
//@ class-fields
class C {
  a = 1
  b = this.a + 1
  static s = 'st'
  #p = 3
  getP() { return this.#p }
  setP(v) { this.#p = v; return this }
}
const c = new C()
p(c.a, c.b, C.s, c.getP(), c.setP(9).getP(), JSON.stringify(c), Object.keys(c).join())
//@ class-derived-fields
class A { constructor() { this.x = 1 } }
class B extends A { y = this.x + 1 }
p(JSON.stringify(new B()))
//@ class-this-before-super
class A {}
class B extends A { constructor() { this.x = 1; super() } }
new B()
//@ class-extends-error
class MyError extends Error {
  constructor(msg) { super(msg); this.name = 'MyError' }
}
const e = new MyError('bad')
p(e.message, e.name, e instanceof MyError, e instanceof Error, String(e))
//@ class-extends-error-throw
class MyError extends Error {}
throw new MyError('uncaught')
//@ class-extends-array
class Stack extends Array {
  peek() { return this[this.length - 1] }
}
const s = new Stack()
s.push(1, 2, 3)
p(s.peek(), s.length, Array.isArray(s))
//@ class-extends-map
class Cache extends Map {
  getOr(k, d) { return this.has(k) ? this.get(k) : d }
}
const m = new Cache()
m.set('a', 1)
p(m.getOr('a', 0), m.getOr('b', 0), m.size)
//@ class-expression
const K = class Named { who() { return Named.name } }
p(K.name, new K().who())
//@ class-computed-method
const k = 'dyn'
class A { [k]() { return 1 } static ['s' + k]() { return 2 } }
p(new A().dyn(), A.sdyn())
//@ class-static-block
class A { static x = 1; static { A.y = A.x + 1 } }
p(A.y)
//@ class-to-string
class A { toString() { return 'A!' } }
p(`${new A()}`, String(new A()), new A() + '')
//@ class-getter-setter-static
class T {
  static #count = 0
  static get count() { return T.#count }
  static bump() { T.#count++ }
}
T.bump(); T.bump()
p(T.count)
//@ class-async-method
class S { async get(x) { return x * 2 } }
const v = await new S().get(21)
p(v)
//@ class-instanceof-symbol-free
class A {}
class B {}
p(new A() instanceof B, Object.getPrototypeOf(new A()) === A.prototype)
//@ class-super-property-static
class A { static hi() { return 'A' } }
class B extends A { static hi() { return super.hi() + 'B' } }
p(B.hi())
//@ class-method-enumerable
class A { m() {} }
const a = new A()
const keys = []
for (const k in a) keys.push(k)
p(keys.length, JSON.stringify(Object.getOwnPropertyDescriptor(A.prototype, 'm') && 1))
//@ class-redeclare
class A {}
class A {}
//@ class-tdz
const x = new A()
class A {}
//@ privacc-33
class C { get #p() { return 1 } set #p(v) { this.v = v } static n(o) { o.#p = 5; return [o.#p, o.v] } } show(C.n(new C()))
//@ privacc-34
class C { static get #s() { return 2 } static t() { return C.#s } } show(C.t())
//@ privacc-35
class C { get #p() { return 1 } static n(o) { o.#p = 5 } } C.n(new C())
//@ privacc-36
class C { set #p(v) {} static n(o) { return o.#p } } C.n(new C())
//@ privacc-37
class C { #m() {} static n(o) { o.#m = 1 } } C.n(new C())
//@ privacc-38
class C { get #p() { return this.v } set #p(v) { this.v = v * 2 } static n(o) { o.#p += 3; return [o.#p, o.#p++, o.#p] } } show(C.n(new C()))
//@ privacc-39
class C { static get #s() { return 2 } static set #s(v) { C.v = v } static t() { C.#s = 9; return [C.#s, C.v] } } show(C.t())
//@ privacc-40
class C { get #p() { throw new Error('g') } static n(o) { return o.#p } } C.n(new C())
//@ privacc-41
class C { get #p() { return 1 } static n(o) { return #p in o } } show(C.n(new C()))
//@ privacc-42
class C { #x = 1; get #p() { return this.#x } set #p(v) { this.#x = v } inc() { this.#p++; return this.#p } } show(new C().inc())
//@ privacc-43
class C { #m() { return this.k } k = 4; call() { return this.#m() } } show(new C().call())
//@ privacc-44
Symbol.prototype[Symbol.toPrimitive].call(1)
//@ privacc-45
const s = Symbol('d'); show([typeof Symbol.prototype[Symbol.toPrimitive], Symbol.prototype[Symbol.toPrimitive].name, Object.getOwnPropertyDescriptor(Symbol.prototype, 'description').get.name, Symbol.prototype[Symbol.toPrimitive].call(s) === s, s.description, Symbol().description, Object.getOwnPropertyNames(Symbol.prototype), Object.getOwnPropertyDescriptor(Symbol.prototype, Symbol.toPrimitive)])
//@ derived-primitive-return
class A {}
class B extends A { constructor() { super(); return 1 } }
class C extends A { constructor() { super(); return undefined } }
class D extends A { constructor() { super(); return { d: 1 } } }
const r = []
try { new B(); r.push("ok") } catch (e) { r.push(e.name + ": " + e.message) }
r.push(new C() instanceof C, JSON.stringify(new D()))
text(r.join(' '))
//@ reflect-construct-newtarget
function A() { this.made = new.target === B }
function B() {}
class C { constructor() { this.nt = new.target.name } }
class D extends C {}
const r1 = Reflect.construct(A, [], B)
const r2 = Reflect.construct(C, [], D)
const P = new Proxy(A, {})
const r3 = Reflect.construct(P, [], B)
text(JSON.stringify([Object.getPrototypeOf(r1) === B.prototype, r1.made, r2.nt, Object.getPrototypeOf(r2) === D.prototype, Object.getPrototypeOf(r3) === B.prototype]))
//@ reflect-construct-returns
function F() { return Object.freeze(Object.create(F.prototype)) }
function G() {}
const kept = Reflect.construct(F, [], G)
text(JSON.stringify([Object.getPrototypeOf(kept) === F.prototype, Object.isFrozen(kept)]))
//@ reflect-construct-many
function A() {}
function B() {}
// zembed spreads at most 256 arguments and throws a RangeError past that, where quickjs-ng builds.
// Either outcome passes, and a crash of the cell fails.
const done = () => text('done')
try { Reflect.construct(A, Array(257), B); done() } catch (e) { if (e instanceof RangeError) done() }
//@ new-target
function F() { return new.target === F }
function G() { const a = () => new.target; return a() }
class K { constructor() { this.t = new.target === K; this.f = (() => () => new.target)()() === K } }
class L extends K {}
const r = [F(), new F() instanceof F, G(), new G() === undefined, new K().t, new K().f, new L().t]
function H() { this.v = typeof new.target }
r.push(new H().v, (function () { return typeof new.target })())
text(JSON.stringify(r))
//@ new-target-methods
const o = { m() { return new.target }, get g() { return new.target }, *gen() { yield new.target }, async a() { return new.target } }
class X { static s() { return new.target } f = (() => new.target)() ; constructor() { this.c = new.target === X } }
const x = new X()
text(JSON.stringify([o.m(), o.g, o.gen().next().value, X.s(), x.f, x.c, typeof (function () { return () => () => new.target })()()()]))
//@ class-computed-fields
// A computed field name converts once, in element order, when the class is defined, and each
// instance defines the field under that key.
const log = []
const k = { toString() { log.push('k'); return 'kk' } }
const s = Symbol('s')
class C { [1 + 1] = 2; static [1 + 1] = 3; [k] = log.length; ['m' + 'n']; static [s] = 9; [(log.push('third'), 'z')] = 'z' }
const c = new C()
const d = new C()
text(JSON.stringify([c[2], C[2], c.kk, d.kk, 'mn' in c, c.mn, C[s], c.z, log, Object.keys(c)]))
//@ array-named-setter
// A dense array may hold a named accessor, and a computed assignment runs its setter.
const a = [1, 2]
let hits = 0
Object.defineProperty(a, 'p', { get() { return 1 }, set(v) { hits += v }, configurable: true })
const key = 'p'
a[key] = 2
a.p = 3
text(JSON.stringify([hits, a.length, a[0]]))
//@ names-whole-value-only
let a = function () {}.name, b = class {}.name, c = (() => 1).name, d = (class { static n = this.name }).n
let e = (function () {}), f = ( /* c */ (class {}) ), g = () => 1
let h; h = (function () {}).name
let { i = (function () {})() ?? function () {} } = {}
const o = { j: (() => 2), k: function () {}.call.name }
text(JSON.stringify([a, b, c, d, e.name, f.name, g.name, h, i.name, o.j.name, o.k]))
//@ lexical-super-reference
class Base {
  get count() { return this.n }
  set count(value) { this.n = value }
}
class Child extends Base {
  #start = 4
  constructor() { (() => () => super())()(); this.n = this.#start }
  increment() { return () => super['count']++ }
}
const child = new Child()
const increment = child.increment()
p(increment.call({ n: 10 }), child.n)
