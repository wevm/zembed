const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ protocol-1
const it = { [Symbol.iterator]() { let i = 0; return { next: () => i < 3 ? { value: i++, done: false } : { value: undefined, done: true } } } }
const out = []; for (const v of it) out.push(v); show([out, [...it], Array.from(it), Math.max(...it)])
//@ protocol-2
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { log.push('n'); return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
for (const v of it) { if (v == 2) break } show(log)
//@ protocol-3
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
function f() { for (const v of it) { if (v == 1) return 'x' + v } } show([f(), log])
//@ protocol-4
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
try { for (const v of it) { if (v == 1) throw new Error('boom') } } catch (e) { log.push(e.message) } show(log)
//@ protocol-5
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); throw new Error('ret') } } } }
try { for (const v of it) { if (v == 1) throw new Error('boom') } } catch (e) { log.push(e.message) } show(log)
//@ protocol-6
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); throw new Error('ret') } } } }
try { for (const v of it) { if (v == 1) break } } catch (e) { log.push(e.message) } show(log)
//@ protocol-7
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return 5 } } } }
try { for (const v of it) { if (v == 1) break } } catch (e) { log.push(e.message) } show(log)
//@ protocol-8
const log = []; const it = { [Symbol.iterator]() { log.push('it'); let i = 0; return { next() { log.push('n'); return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
const [a, b] = it; const [] = it; const [c, ...d] = [1,2,3]; show([a, b, c, d, log])
//@ protocol-9
const it = { [Symbol.iterator]() { let i = 0; return { next() { return i < 4 ? { value: i++, done: false } : { done: true } } } } }
const [a, ...rest] = it; show([a, rest])
//@ protocol-10
for (const x of {}) {}
//@ protocol-11
for (const x of { [Symbol.iterator]: 1 }) {}
//@ protocol-12
for (const x of { [Symbol.iterator]() { return 1 } }) {}
//@ protocol-13
for (const x of { [Symbol.iterator]() { return { next() { return 1 } } } }) {}
//@ protocol-14
for (const x of { [Symbol.iterator]() { return {} } }) {}
//@ protocol-15
const it = { [Symbol.iterator]() { let i = 0; return { next() { return i < 2 ? { value: [i, i++ * 2], done: false } : { done: true } } } } }
show([[...new Map(it)], [...new Set(it)].length, Object.fromEntries(it)])
//@ protocol-16
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
outer: for (const a of [1, 2]) { for (const v of it) { for (const w of it) { if (w == 1) continue outer } } } show(log)
//@ protocol-17
const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
function f() { for (const v of it) { try { return v } finally { log.push('f') } } } show([f(), log])
//@ protocol-18
const a = [1, 2, 3]; a[Symbol.iterator] = function* () {}; show(1)
//@ protocol-19
const a = [1, 2, 3]; a[Symbol.iterator] = () => ({ next: () => ({ done: true }) }); show([...a])
//@ protocol-20
async function g() { const log = []; const it = { [Symbol.iterator]() { let i = 0; return { next() { return { value: i++, done: false } }, return() { log.push('r'); return {} } } } }
for (const v of it) { await null; if (v == 2) break } return log } show(await g())
//@ protocol-21
show(await Promise.all({ [Symbol.iterator]() { let i = 0; return { next: () => i < 2 ? { value: i++, done: false } : { done: true } } } }))
//@ symbol-1
const s = Symbol('a'); show([typeof s, String(s), s.toString(), s.description, Symbol().description])
//@ symbol-2
const s = Symbol.for('k'); show([s === Symbol.for('k'), Symbol.keyFor(s), Symbol.keyFor(Symbol('x'))])
//@ symbol-3
const s = Symbol('t'); const o = {[s]: 1, a: 2}; show([Object.keys(o), o[s], JSON.stringify(o), Object.getOwnPropertySymbols(o).length])
//@ symbol-4
show([typeof Symbol.iterator, String(Symbol.iterator), Symbol.iterator in [], typeof [][Symbol.iterator]])
//@ symbol-5
show('' + Symbol('x'))
//@ symbol-6
show(Symbol('x') + 1)
//@ symbol-7
show(`${Symbol('x')}`)
//@ symbol-8
show(new Symbol())
//@ symbol-9
const it = 'ab'[Symbol.iterator](); show([it.next(), it.next(), it.next()])
//@ symbol-10
const m = new Map([[1,2]]); show([...m[Symbol.iterator]()])
//@ symbol-11
show([Symbol('a') == Symbol('a'), Object(Symbol('q')) instanceof Symbol])
//@ symbol-12
const s = Symbol('z'); const o = {}; o[s] = 5; const ks = []; for (const k in o) ks.push(k); show([ks, Object.entries(o)])
//@ symbol-13
show(Symbol.prototype.toString.call(1))
//@ symbol-14
show(JSON.stringify({a: Symbol('x'), b: [Symbol('y')]}))
//@ symbol-more-1
show(Symbol('x'))
//@ symbol-more-2
console.log(Symbol('x'), [Symbol()], {k: Symbol.iterator}); show(1)
//@ symbol-more-3
const o = {[Symbol.toStringTag]: 'Foo'}; show(String(o))
//@ symbol-more-4
// quickjs-ng has no Symbol.metadata, which djs and the decorators proposal define.
show(Object.getOwnPropertyNames(Symbol).filter((k) => k !== 'metadata'))
//@ symbol-more-5
const s = Symbol('a'); const o = {}; Object.defineProperty(o, s, {value: 1}); show([o[s], Reflect === undefined])
//@ box-1
show([typeof Object(5), Object(5) + 1, Object('ab').length, Object('ab')[1], Object(true) instanceof Boolean, String(Object('x'))])
//@ box-2
show([typeof new Number(5), new Number(5) + 1, new String('ab').length, JSON.stringify([new String('q'), new Number(2), new Boolean(false)])])
//@ box-3
const s = Symbol('q'); const b = Object(s); show([typeof b, b instanceof Symbol, b.description, b.toString(), b.valueOf() === s, Object.keys(Object('ab'))])
//@ box-4
show([Object(null) instanceof Object, Object(undefined) instanceof Object, Object.getPrototypeOf(Object(1)) === Number.prototype])
//@ function-names-1
show(Object.getOwnPropertyNames(function f() {}))
//@ function-names-2
show(Object.getOwnPropertyNames(() => 1))
//@ function-names-3
show(Object.getOwnPropertyNames(class A { static x = 1; static m() {} }))
//@ function-names-4
show(Object.getOwnPropertyNames(Math.max))
//@ function-names-5
show(Object.getOwnPropertyNames(Array).slice(0, 6))
//@ function-names-6
show(Object.getOwnPropertyNames(function* g() {}))
//@ function-names-7
function f() {} f.prototype; show(Object.getOwnPropertyNames(f))
//@ function-names-8
function f() {} f.x = 1; show([Object.keys(f), Object.getOwnPropertyNames(f)])
//@ function-names-9
show(Object.getOwnPropertyNames(async function f() {}))
//@ function-names-10
show(Object.getOwnPropertyNames({ m() {} }.m))
//@ native-frames-1
function f() { throw new Error('x') } f.call(null)
//@ native-frames-2
function f() { throw new Error('x') } [1].map(f)
//@ native-frames-3
function f() { null.x } f.apply(null, [])
//@ native-frames-4
const A = () => 1; new A()
//@ native-frames-5
function* g() {} new g()
//@ native-frames-6
const o = { m() {} }; new o.m()
//@ native-frames-7
show(Symbol('a') == Symbol('a'))
//@ native-frames-8
show(JSON.stringify({a: Symbol('x'), b: [Symbol('y')]}))
//@ helpers-63
show([Object.prototype.toString.call([].values()), Object.prototype.toString.call([].values().map(x => x)), Object.prototype.toString.call(Iterator.prototype), typeof Iterator.from, Iterator.length, Iterator.name])
//@ helpers-64
new Iterator()
//@ helpers-65
Iterator()
//@ helpers-66
class I extends Iterator { next() { return { done: true } } } show([new I() instanceof Iterator, [...new I()]])
//@ helpers-67
[1].values().map(1)
//@ helpers-68
const it = [1, 2, 3, 4].values(); show([it.map(x => x * 2).filter(x => x > 2).take(2).toArray(), it.next()])
//@ helpers-69
show([[1, 2, 3].values().drop(1).toArray(), [1, 2].values().flatMap(x => [x, x]).toArray(), [1, 2, 3].values().reduce((a, b) => a + b), [1, 2].values().some(x => x > 1), [1, 2].values().every(x => x > 1), [1, 2].values().find(x => x > 1)])
//@ helpers-70
const r = []; [1, 2].values().forEach((x, i) => r.push([x, i])); show(r)
//@ helpers-71
show(Iterator.from({ next() { return { done: true } } }).toArray())
//@ helpers-72
const h = [1, 2].values().map(x => x); show([h.next(), h.return(), h.next(), Object.getOwnPropertyNames(Object.getPrototypeOf(h))])
//@ helpers-73
[].values().reduce((a, b) => a)
//@ helpers-74
[1].values().take(-1)
//@ helpers-75
let closed = 0; const src = { next() { return { value: 1, done: false } }, return() { closed++; return {} }, __proto__: Iterator.prototype }; const t = src.take(1); show([t.next(), t.next(), closed])
//@ helpers-76
let closed = 0; const src = { i: 0, next() { return { value: this.i++, done: false } }, return() { closed++; return {} }, __proto__: Iterator.prototype }; show([src.find(x => x > 2), closed, src.some(x => x === 5), closed])
//@ helpers-77
show([[1, 2, 3, 4, 5].values().chunks(2).toArray(), [1, 2, 3].values().windows(2).toArray(), [1,2].values().includes(2), [1, 2].values().join('-')])
//@ helpers-78
function* g() { yield 1 } show([Object.getPrototypeOf(Object.getPrototypeOf(g.prototype)) === Iterator.prototype, typeof g().map])
//@ iter-map-done
const m = new Map([['a', 1]]); const it = m.keys(); it.next(); it.next(); m.set('b', 2); show(it.next())
//@ iter-set-done
const s = new Set([1]); const it = s.values(); it.next(); it.next(); s.add(2); show(it.next())
//@ iter-array-done
const a = [1]; const it = a.values(); it.next(); it.next(); a.push(2); show(it.next())
//@ iter-next-under-collection
const m = new Map(); for (let i = 0; i < 2000; i++) m.set(i, i); let n = 0, sum = 0; const it = m.values(); for (let r = it.next(); !r.done; r = it.next()) { n++; sum += r.value; const junk = []; for (let j = 0; j < 20; j++) junk.push({ j }) } show([n, sum])
//@ iterator-helper-return-early
const log = []
const src = { next() { return { done: false, value: 1 } }, return() { log.push('closed'); return {} }, [Symbol.iterator]() { return this } }
Object.setPrototypeOf(src, Iterator.prototype)
src.map((x) => x).return()
const src2 = { next() { return { done: false, value: 1 } }, return() { log.push('closed2'); return {} } }
Object.setPrototypeOf(src2, Iterator.prototype)
show([src2.map((x) => x).take(0).toArray(), log])
//@ iterator-getter
const xs = { get [Symbol.iterator]() { return function* () { yield 1; yield 2 } } }
const out = []
for (const v of xs) out.push(v)
text(JSON.stringify([[...xs], out]))
//@ for-member-targets
const r = []
const o = {}
const arr = []
const k = 'p'
let a, b
for (o.p of [1]) r.push(o.p)
for (arr[0] of [2]) r.push(arr[0])
for (o[k] of [3]) r.push(o.p)
for (o.of of [4]) r.push(o.of)
for ((a) of [5]) r.push(a)
for ([a, b] of [[6, 7]]) r.push(a + b)
for ({ a, b = 9 } of [{ a: 8 }]) r.push(a + b)
for ([o.x, o['y']] of [[10, 11]]) r.push(o.x + o.y)
for (arr[1] in { z: 1 }) r.push(arr[1])
const fs = []
for (o.v of [1, 2]) fs.push(() => o.v)
r.push(fs.map((f) => f()).join())
text(JSON.stringify(r))
//@ for-target-frozen
const q = Object.freeze({ v: 1 })
try { for (q.v of [2]) {} } catch (e) { text(e.name) }
//@ for-target-call
for (f() of []) {}
//@ for-target-junk
for (a + b of []) {}
//@ iter-result-getters
// A result's `done` and `value` getters run in for-of, spread, destructuring, and Array.from,
// each once per step, and a getter's throw ends the iteration without closing the iterator.
// The getters read `arguments`, so starting their frames allocates.
const log = []
const source = (n, poison) => ({
  [Symbol.iterator]() {
    let i = 0
    return {
      next() {
        const k = i++
        return {
          get done() { log.push('d' + k + arguments.length); return k >= n },
          get value() { log.push('v' + k + arguments.length); if (k === poison) throw new Error('v' + k); return { k, pad: 'x'.repeat(200) } },
        }
      },
      return() { log.push('closed'); return {} },
    }
  },
})
const seen = []
for (const x of source(3)) seen.push(x.k)
const spread = [...source(2)].map((x) => x.k)
const [a, b] = source(5)
const from = Array.from(source(2), (x) => x.k)
let caught = ''
try { for (const x of source(4, 1)) seen.push(x.k) } catch (e) { caught = e.message }
show([seen, spread, a.k, b.k, from, caught, log.join(' ')])
//@ helpers-argument-order
const log = []; const it = { __proto__: Iterator.prototype, get next() { log.push('get next'); return () => ({ done: true }) }, return() { log.push('return'); return {} } }
for (const [m, a] of [['map', 1], ['filter', null], ['take', -1], ['drop', NaN], ['chunks', 0], ['windows', 2.5], ['includes', 'x'], ['every', {}]]) { try { m === 'includes' ? it.includes(1, a) : it[m](a) } catch (e) { log.push(m + ' ' + e.name) } }
show(log)
//@ helpers-value-getter-throws
const log = []; const src = { __proto__: Iterator.prototype, next() { return { done: false, get value() { throw new Error('value') } } }, return() { log.push('return'); return {} } }
for (const m of ['map', 'filter', 'flatMap']) { try { src[m]((x) => x).next() } catch (e) { log.push(m + ' ' + e.message) } }
for (const m of ['take', 'drop']) { try { src[m](1).next() } catch (e) { log.push(m + ' ' + e.message) } }
try { src.toArray() } catch (e) { log.push('toArray ' + e.message) }
show(log)
//@ helpers-callback-error-wins
const log = []; const src = { __proto__: Iterator.prototype, i: 0, next() { return { done: false, value: this.i++ } }, return() { log.push('return'); throw new Error('close') } }
const boom = () => { throw new Error('callback') }
for (const m of ['map', 'filter', 'flatMap']) { try { src[m](boom).next() } catch (e) { log.push(m + ' ' + e.message) } }
for (const m of ['forEach', 'some', 'every', 'find', 'reduce']) { try { src[m](boom) } catch (e) { log.push(m + ' ' + e.message) } }
try { const h = src.map((x) => x); h.next(); h.return() } catch (e) { log.push('return at yield ' + e.message) }
show(log)
//@ helpers-chunks-windows
const it = () => [1, 2, 3, 4, 5].values()
show([it().chunks(2).toArray(), it().windows(3).toArray(), [1, 2].values().windows(3).toArray(), [1, 2].values().windows(3, 'allow-partial').toArray(), it().includes(1, 1), it().includes(2, 1), it().join('-')])
//@ iterator-concat
const log = []; const tracked = (name, xs) => ({ [Symbol.iterator]() { log.push('open ' + name); const it = xs.values(); return { next: () => it.next(), return() { log.push('close ' + name); return {} } } } })
const c = Iterator.concat(tracked('a', [1, 2]), tracked('b', []), tracked('c', [3]))
log.push(c.next().value, c.next().value, c.next().value, JSON.stringify(c.return()), JSON.stringify(c.next()))
log.push(Iterator.concat([1], new Set([2]), 'xy'.split('')).toArray().join())
for (const bad of [1, {}]) { try { Iterator.concat(bad) } catch (e) { log.push(e.name) } }
show([log, Iterator.concat.length, Object.prototype.toString.call(Iterator.concat())])
//@ iterator-zip
const z = (xs, o) => Iterator.zip(xs, o).toArray()
const out = [z([[1, 2, 3], ['a', 'b']]), z([[1, 2, 3], ['a', 'b']], { mode: 'longest', padding: [0, 'z'] }), z([[1], []], { mode: 'longest' })]
try { z([[1, 2], [1]], { mode: 'strict' }) } catch (e) { out.push(e.name) }
try { z([[1], [1, 2]], { mode: 'strict' }) } catch (e) { out.push(e.name) }
for (const o of [{ mode: 'fast' }, { mode: 'longest', padding: {} }, 1]) { try { Iterator.zip([], o) } catch (e) { out.push(e.name) } }
out.push(Iterator.zipKeyed({ a: [1, 2], b: 'xy'.split(''), c: undefined }).toArray(), Iterator.zipKeyed({ a: [1, 2], b: [3] }, { mode: 'longest', padding: { b: 9 } }).toArray())
show([out, Iterator.zip.length, Iterator.zipKeyed.length])
//@ iterator-zip-close-order
const log = []; const src = (n) => ({ [Symbol.iterator]() { return { next: () => ({ done: false, value: n }), return() { log.push('close ' + n); return {} } } } })
const h = Iterator.zip([src(1), src(2), src(3)]); h.next(); h.return()
const s = Iterator.zip([src(4), [], src(5)]); log.push(JSON.stringify(s.next()))
const f = Iterator.zip([src(6), src(7)]); f.return()
show(log)
//@ helpers-discarded
let n = 0
for (let i = 0; i < 200000; i++) n += [i].values().map((x) => x + 1).toArray()[0]
for (let i = 0; i < 200000; i++) n += Iterator.from({ next() { return { done: true } } }).toArray().length
text(String(n))
//@ return-through-iterator-finally
//= 34:inner,outer
const closed = []
function* items(name) {
  try { yield 1 } finally { closed.push(name) }
}
function choose() {
  for (const x of items('outer')) {
    for (const y of items('inner')) {
      try { return 12 } finally { return 32 + x + y }
    }
  }
}
text(choose() + ':' + closed.join())
