const show = (v) => text(JSON.stringify(v))
//@ jobs-settle-once
const log = []; let res, rej; const p = new Promise((a, b) => { res = a; rej = b }); p.then((v) => log.push('f' + v), (e) => log.push('r' + e)); rej(1); res(2); rej(3); p.then((v) => log.push('f' + v), (e) => log.push('r' + e)); await null; await null; show(log)
//@ jobs-handler
const log = []; let res, rej; const a = new Promise((x) => { res = x }); const b = new Promise((x, y) => { rej = y }); a.then(() => log.push('a-f'), () => log.push('a-r')); b.then(() => log.push('b-f'), () => log.push('b-r')); res(); rej(); Promise.resolve().then(() => log.push('c-f'), () => log.push('c-r')); Promise.reject().then(() => log.push('d-f'), () => log.push('d-r')); await null; await null; show(log)
//@ jobs-order
const log = []; let res; const p = new Promise((a) => { res = a }); for (const n of [1, 2, 3]) p.then(() => log.push(n)); Promise.resolve().then(() => log.push('x')); res(); p.then(() => log.push(4)); await null; await null; show(log)
//@ jobs-all-run
const log = []; let res; const p = new Promise((a) => { res = a }); p.then(() => log.push(1)); p.then(() => log.push(2)); res(); await null; await null; show(log)
//@ jobs-last
let res; const p = new Promise((a) => { res = a }); p.then(() => text('ran')); res()
//@ jobs-native-throw
try { await Promise.resolve('%').then(decodeURIComponent); text('no') } catch (e) { text(e.name) }
//@ jobs-already-resolved
const p = new Promise((resolve, reject) => { resolve(Promise.resolve(1)); reject(2) }); try { show(await p) } catch (e) { show(['rej', e]) }
//@ jobs-thenable-throws
try { await Promise.resolve({ then() { throw new Error('boom') } }); text('no') } catch (e) { text(e.message) }
//@ jobs-executor-throws-after-resolve
const p = new Promise((resolve) => { resolve(Promise.resolve(1)); throw new Error('late') }); show(await p)
//@ jobs-adoption-pair
const t = { then(r, j) { r(1); j(2); r(3) } }; show(await Promise.resolve(t))
//@ jobs-bound-handler
show(await Promise.resolve(1).then(((x) => x + 1).bind(null)))
//@ jobs-native-handler-redirect
const v = await Promise.resolve({ toString() { return 'ok' } }).then(String)
show([v, String(5)])
//@ jobs-resolving-handler-chain
// Resolving functions as handlers, many at once, each derived promise with its own reaction, so
// settling them grows the job queue.
const outs = []
let settled = 0
for (let i = 0; i < 300; i++) {
  outs.push(new Promise((resolve, reject) => {
    Promise.resolve({ i, pad: 'x'.repeat(i % 40) }).then(resolve, reject).then(() => settled++)
  }))
}
const all = await Promise.all(outs)
await null
show([all.length, all[299].i, all.reduce((s, o) => s + o.pad.length, 0), settled])
//@ promise-all-noniterable
const r = []
for (const f of ['all', 'allSettled', 'race', 'any']) {
  for (const v of [42, { 0: 1, length: 1 }]) {
    try { r.push(JSON.stringify(await Promise[f](v))) } catch (e) { r.push(e.name) }
  }
}
text(r.join(' '))
//@ promise-combinator-protocol
// A throwing `then` closes the input iterator, and a subclass reaches `then`, `resolve`, and
// each combinator through its constructor and `Symbol.species`.
const log = []
const p = Promise.resolve(1)
Object.defineProperty(p, 'then', { value() { throw new Error('then') } })
const iter = { [Symbol.iterator]() { return { next: () => ({ done: false, value: p }), return() { log.push('closed'); return {} } } } }
for (const f of ['all', 'allSettled', 'race', 'any']) {
  try { await Promise[f](iter) } catch (e) { log.push(f + ':' + e.message) }
}
let made = 0
class P extends Promise { constructor(x) { made++; super(x) } }
const r = P.resolve(2).then((v) => v * 3)
log.push(r instanceof P, made, await r)
const all = P.all([1, P.resolve(2)])
log.push(all instanceof P, JSON.stringify(await all), Promise.resolve(p) === p, P.resolve(p) === p)
show(log)
