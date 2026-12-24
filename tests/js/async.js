const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ realm-tables-outgrown
let junk = []; for (let i = 0; i < 3000; i++) junk.push({ i }); junk = null; const saved = [globalThis.Map, Object.prototype.toString, Array.prototype.map, Math.max, JSON.parse]; const held = []; const at = [[globalThis, 'Map'], [Object.prototype, 'toString'], [Array.prototype, 'map'], [Math, 'max'], [JSON, 'parse']]; for (const [o, k] of at) { const v = { k }; o[k] = v; held.push(v); for (let i = 0; i < 12; i++) Object.defineProperty(o, 'zz' + i, { value: i, configurable: true }) } at.forEach(([o, k], i) => { o[k] = saved[i] }); let more = []; for (let i = 0; i < 3000; i++) more.push([i]); more = null; show([await tools.wait(held.length), held[3].k, Math.max(1, 2), Math.zz11])
//@ await-settled-order
const log = []
await null
const p = Promise.resolve('p')
p.then(() => log.push('then'))
log.push(await p)
log.push(await 7)
async function inner() { log.push('in1'); await 1; log.push('in2') }
inner(); log.push('after-call')
await 0
Promise.resolve().then(() => log.push('micro'))
log.push(await Promise.resolve('q'))
let r; try { await Promise.reject(new Error('no')) } catch (e) { r = e.message }
log.push(r)
const t = { then(f) { log.push('thenable'); f('t') } }
log.push(await t)
let n = 0; for (let i = 0; i < 1000; i++) n += await i
log.push(n)
show(log)
//@ async-1
const r = []; for await (const x of [Promise.resolve(1), 2]) r.push(x); show(r)
//@ async-2
const it = { [Symbol.asyncIterator]() { let i = 0; return { next: async () => ({ value: i, done: i++ > 2 }) } } }; const r = []; for await (const x of it) r.push(x); show(r)
//@ async-3
const o = { async *m() { yield 1 } }; class C { static async *s() { yield 2 } }; const r = []; for await (const x of o.m()) r.push(x); for await (const x of C.s()) r.push(x); show(r)
//@ async-4
const results = await Promise.all([1, 2].map(async (x) => { const r = []; for await (const y of [x, x * 10]) r.push(y); return r })); show(results)
//@ async-5
for await (const x of 5) {}
//@ async-6
const it = { [Symbol.asyncIterator]() { return { next: () => 1 } } }; for await (const x of it) {}
//@ async-7
const it = { [Symbol.asyncIterator]() { return { next: async () => ({ value: 1, done: false }), return: () => 1 } } }; for await (const x of it) { break }
//@ async-8
const it = { [Symbol.asyncIterator]() { return { next: async () => ({ value: 1, done: false }), return: () => { text('ret'); throw new Error('r') } } } }; try { for await (const x of it) { throw new Error('body') } } catch (e) { show(e.message) }
//@ async-9
const it = { [Symbol.asyncIterator]() { return { next: async () => ({ value: 1, done: false }), return: async () => { text('ret'); return {} } } } }; async function f() { for await (const x of it) { return 'r' } } show(await f())
//@ async-10
const log = []; const it = { [Symbol.asyncIterator]() { let i = 0; return { next: async () => ({ value: i, done: i++ > 3 }) } } }; outer: for await (const x of it) { if (x === 1) continue; if (x === 3) break outer; log.push(x) } show(log)
//@ async-11
const log = []; (async () => { log.push('a1'); for await (const x of [1, 2]) log.push('a' + x) })(); (async () => { log.push('b1'); await null; log.push('b2'); await null; log.push('b3'); await null; log.push('b4') })(); await null; await null; await null; await null; await null; show(log)
//@ async-12
for await (const [a, b] of [[1, 2]]) show([a, b])
//@ async-13
let x; for await (x of [1]) {} show(x)
//@ async-14
const syncIt = { [Symbol.iterator]() { return { next: () => ({ value: Promise.reject(new Error('rej')), done: false }), return() { text('closed'); return {} } } } }; try { for await (const x of syncIt) {} } catch (e) { show(e.message) }
//@ async-15
const it = { [Symbol.asyncIterator]() { let i = 0; return { next: async () => ({ value: i, done: i++ > 3 }) } } }; for await (const x of it) { if (x === 1) continue; text(String(x)) }
//@ async-16
const it = { [Symbol.asyncIterator]() { let i = 0; return { next: async () => ({ value: i, done: i++ > 3 }) } } }; for await (const x of it) { if (x === 3) break; text(String(x)) }
//@ async-17
outer: for await (const x of [1,2]) { text(String(x)) }
//@ async-18
for await (const x of [1,2]) { break } text('after')
//@ async-19
const it = { [Symbol.asyncIterator]() { return { next: async () => ({ value: 1, done: false }) } } }; for await (const x of it) { break } text('after')
//@ async-20
const it = { [Symbol.asyncIterator]() { return { next: async () => ({ value: 1, done: false }), return() { text('r'); return {} } } } }; for await (const x of it) { break } text('after')
//@ async-21
const it = { [Symbol.asyncIterator]() { return { next: () => ({ value: 1, done: false }), return() { text('r'); return {} } } } }; for await (const x of it) { break } text('after')
//@ async-22
const it = { [Symbol.asyncIterator]() { return { next: () => 1 } } }; for await (const x of   (it)) {}
//@ async-23
const it = { [Symbol.asyncIterator]() { return { next: () => 1 } } }; for await (const x of [it][0]) {}
//@ async-24
const it = { [Symbol.asyncIterator]() { return { next: () => 1 } } }; for await (const x of it  ) {}
//@ async-25
const o = { async *[Symbol.asyncIterator]() { yield 'a'; yield 'b' } }; const r = []; for await (const x of o) r.push(x); show(r)
//@ async-26
class C { async *gen() { yield this.v } v = 7 } const r = []; for await (const x of new C().gen()) r.push(x); show(r)
//@ async-yield-star
const log = []
const poisoned = { [Symbol.asyncIterator]() { return this }, next() { return { get done() { throw new Error('done getter') } } } }
async function* a() { try { yield* poisoned } catch (e) { log.push('caught ' + e.message) } }
const sync = { [Symbol.iterator]() { return this }, next() { return { value: 1, done: false } }, return() { log.push('closed'); return {} } }
async function* b() { yield* sync }
const ticks = { [Symbol.asyncIterator]() { return this }, next() { return { done: false } }, get return() { log.push('get return') } }
async function* c() { yield* ticks }
const run = async () => {
  log.push(JSON.stringify(await a().next()))
  const ib = b()
  await ib.next()
  try { await ib.throw(new Error('x')) } catch (e) { log.push(e.name) }
  const bad = { [Symbol.iterator]() { return this }, next() { return { value: 1, done: false } }, throw() { return { get done() { throw new Error('throw result') } } } }
  const id = (async function* () { yield* bad })()
  await id.next()
  try { await id.throw(new Error('y')) } catch (e) { log.push(e.message) }
  const ic = c()
  ic.next()
  const done = ic.return({ then(r) { log.push('then'); r(5) } })
  await Promise.resolve().then(() => log.push('tick'))
  await done
  for (const src of ['function* g() { yield\n* 1 }', 'function* g() { yield * 1 }']) {
    try { new Function(src); log.push('ok') } catch (e) { log.push(e.name) }
  }
  show(log)
}
run()
//@ async-gen-discarded
let n = 0
for (let i = 0; i < 200000; i++) { const g = (async function* () { yield i })(); n += (await g.next()).value }
const proto = Object.getPrototypeOf((async function* () {})())
const out = []
for (const o of [Object.create(proto), (function* () {})(), {}]) { try { await proto.next.call(o) } catch (e) { out.push(e.name) } }
text(n + ' ' + out.join())
//@ tool-input-promises
const a = tools.echo(1)
const all = tools.echo({ a, b: [Promise.resolve(2), { c: 'c' }], d: Promise.resolve(3) })
show(await all)
let r; try { await tools.echo({ e: Promise.reject(new Error('no')) }) } catch (e) { r = e.message }
show([r, await tools.echo(Promise.resolve([4]))])
