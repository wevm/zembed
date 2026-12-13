const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ generator-1
function* g() { yield 1; yield 2; return 3 } const it = g(); show([it.next(), it.next(), it.next(), it.next()])
//@ generator-2
function* g() { const x = yield 1; const y = yield x + 1; return y * 2 } const it = g(); show([it.next(5).value, it.next(10).value, it.next(7)])
//@ generator-3
function* g() { let i = 0; while (true) yield i++ } const out = []; for (const v of g()) { if (v > 4) break; out.push(v) } show(out)
//@ generator-4
function* g() { yield* [1, 2]; yield* 'ab'; yield 9 } show([...g()])
//@ generator-5
const log = []; function* g() { try { yield 1; yield 2 } finally { log.push('fin') } } for (const v of g()) break; show(log)
//@ generator-6
function* g() { try { yield 1 } catch (e) { yield 'caught ' + e } } const it = g(); it.next(); show([it.throw('x'), it.next()])
//@ generator-7
function* g() { yield 1 } const it = g(); show([it.return(5), it.next()])
//@ generator-8
function* g() { try { yield 1 } finally { yield 'f' } } const it = g(); it.next(); show([it.return(5), it.next(), it.next()])
//@ generator-9
function* g() { yield 1 } const it = g(); it.throw(new Error('early'))
//@ generator-10
function* g() { it.next() } const it = g(); it.next()
//@ generator-11
const o = { *gen() { yield this.x }, x: 4 }; class C { *m() { yield 1; yield 2 } static *s() { yield 's' } } show([[...o.gen()], [...new C().m()], [...C.s()]])
//@ generator-12
function* g(a, b = a * 2) { yield a; yield b } show([...g(3)])
//@ generator-13
function* g(a = boom()) {} g()
//@ generator-14
function* g() {} new g()
//@ generator-15
function* g() {} show([typeof g().next, g()[Symbol.iterator]() instanceof Object, Object.getPrototypeOf(g()) === g.prototype, String(g)])
//@ generator-16
function* fib() { let [a, b] = [0, 1]; for (;;) { yield a; [a, b] = [b, a + b] } } const out = []; for (const x of fib()) { if (out.length == 10) break; out.push(x) } show(out)
//@ generator-17
function* g() { yield 1; yield 2 } const [a, b, c] = g(); show([a, b, c, Array.from(g()), new Set(g()).size, Math.max(...g())])
//@ generator-18
async function f() { function* g() { yield 1; yield 2 } let s = 0; for (const v of g()) { await null; s += v } return s } show(await f())
//@ generator-19
function* g() { const r = yield* inner(); yield r } function* inner() { yield 'a'; return 'r' } show([...g()])
//@ generator-20
function* g() { yield 1 } const it = g(); show(it.next.call({}))
//@ generator-21
function* g() { yield
 2 } show([...g()])
//@ generator-22
function* g() { return yield yield 1 } const it = g(); show([it.next(), it.next('a'), it.next('b'), it.next()])
//@ generator-23
const log = []; function* g() { try { yield 1 } finally { log.push('f') } } const it = g(); it.next(); try { it.throw(new Error('e')) } catch (e) { log.push(e.message) } show([log, it.next()])
//@ generator-24
function* g() { for (const x of [1, 2, 3]) { try { yield x } finally { } } } show([...g()])
//@ yield-star-1
function* g() { const r = yield* inner(); yield r } function* inner() { yield 'a'; return 'r' } show([...g()])
//@ yield-star-2
function* inner() { const x = yield 1; const y = yield x; return y } function* g() { const r = yield* inner(); return 'done:' + r } const it = g(); show([it.next('ignored'), it.next('X'), it.next('Y'), it.next()])
//@ yield-star-3
function* inner() { try { yield 1 } catch (e) { yield 'inner caught ' + e } } function* g() { yield* inner() } const it = g(); it.next(); show([it.throw('boom'), it.next()])
//@ yield-star-4
const log = []; function* inner() { try { yield 1; yield 2 } finally { log.push('inner fin') } } function* g() { try { yield* inner() } finally { log.push('outer fin') } } const it = g(); it.next(); show([it.return(7), log])
//@ yield-star-5
function* g() { yield* [1, 2] } const it = g(); it.next(); it.throw(new Error('no throw'))
//@ yield-star-6
function* g() { yield* [1, 2] } const it = g(); it.next(); show([it.return(3), it.next()])
//@ yield-star-7
const log = []; const inner = { [Symbol.iterator]() { return this }, next(v) { log.push(['n', v]); return { value: log.length, done: log.length > 2 } }, return(v) { log.push(['r', v]); return { value: 'rv', done: true } } }
function* g() { const r = yield* inner; log.push(['res', r]) } const it = g(); show([it.next('a'), it.next('b'), it.next('c'), log])
//@ yield-star-8
const log = []; const inner = { [Symbol.iterator]() { return this }, next(v) { return { value: 1, done: false } }, return(v) { log.push(['r', v]); return { value: 'rv', done: false } } }
function* g() { yield* inner } const it = g(); it.next(); show([it.return('q'), log])
//@ yield-star-9
function* g() { yield* 5 }  [...g()]
//@ yield-star-10
function* g() { yield* { [Symbol.iterator]() { return { next() { return 3 } } } } } [...g()]
//@ yield-star-11
function* g() { const r = yield* (function* () { return 4 })(); yield r } show([...g()])
//@ yield-star-12
function* g() { yield* g2(); } function* g2() { yield* [1, [2, 3]] } show(Array.from(g()))
//@ yield-star-13
const res = { value: 'v', done: false, extra: 1 }; const inner = { [Symbol.iterator]() { return this }, next() { return res } }
function* g() { yield* inner } const it = g(); show([it.next() === res])
//@ genfn-38
const GF = Object.getPrototypeOf(function* () {}).constructor; show([GF.name, GF.length, Object.getOwnPropertyNames(GF), Object.getPrototypeOf(GF) === Function, String(GF.prototype[Symbol.toStringTag])])
//@ genfn-39
const AF = Object.getPrototypeOf(async function () {}).constructor; show([AF.name, Object.getOwnPropertyNames(AF.prototype), Object.getPrototypeOf(AF.prototype) === Function.prototype, AF.prototype.prototype])
//@ genfn-40
function* g() {}; const G = Object.getPrototypeOf(g); show([Object.getOwnPropertyDescriptor(G, 'prototype'), Object.getOwnPropertyDescriptor(G.prototype, 'constructor'), g instanceof G.constructor])
//@ genfn-41
class A { *m() {} async n() {} } show([Object.getPrototypeOf(A.prototype.m).constructor.name, Object.getPrototypeOf(A.prototype.n).constructor.name, Object.getPrototypeOf(async () => {}).constructor.name])
//@ genfn-42
show([Object.prototype.toString.call(function* () {}), Object.prototype.toString.call(async () => {}), typeof (function* () {}).call])
//@ genfn-43
function* g() { yield 1 } const it = g(); show([Object.getPrototypeOf(it) === g.prototype, it instanceof g, it.constructor === Object.getPrototypeOf(g), it.next()])
//@ genfn-44
const AF = Object.getPrototypeOf(async function () {}).constructor; show([AF.name, Object.getOwnPropertyNames(AF.prototype), Object.getPrototypeOf(AF.prototype) === Function.prototype, AF.prototype.prototype])
//@ generator-var-return
function* g() {
  var x = 1
  try { yield x } finally { x = 2 }
}
const it = g()
it.next()
function* h() { var n = 0; for (const v of [1, 2]) yield v + n }
const hi = h()
hi.next()
text(JSON.stringify([it.return(5), it.next(), hi.return(7), hi.next()]))
//@ generator-method-shadow
function* numbers() { yield 1; yield 2; yield 3 }
const it = numbers()
function read() { return it.next().value }
const first = read()
numbers.prototype.next = () => ({ value: 41 })
const shadow = read()
delete numbers.prototype.next
show([first, shadow, read()])
//@ generator-target-close
const log = []
const source = {
  [Symbol.iterator]() { return this },
  get next() { log.push('next'); return () => { log.push('step'); return {} } },
  get return() { log.push('return'); return () => null }
}
function* assign() { const target = {}; [target[yield 'key']] = source }
const it = assign()
log.push(it.next().value)
try { it.return(1) } catch (e) { log.push(e.name) }
show(log)
