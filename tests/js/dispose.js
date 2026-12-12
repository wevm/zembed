const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ dispose-1
const e = new SuppressedError(new Error('a'), 'b', 'msg'); show([e.name, e.message, Object.getOwnPropertyNames(e), e.error.message, e.suppressed, SuppressedError.length, Object.getOwnPropertyNames(SuppressedError.prototype), Object.getPrototypeOf(SuppressedError) === Error, String(e)])
//@ dispose-2
const e = SuppressedError(1, 2); show([Object.getOwnPropertyNames(e), e.message, 'message' in e])
//@ dispose-3
const e = new SuppressedError(1, 2, undefined, { cause: 3 }); show([Object.getOwnPropertyNames(e), e.cause])
//@ dispose-4
show([Object.getOwnPropertyNames(DisposableStack.prototype), Object.getOwnPropertyNames(AsyncDisposableStack.prototype), DisposableStack.length, String(DisposableStack.prototype[Symbol.toStringTag]), DisposableStack.prototype[Symbol.dispose] === DisposableStack.prototype.dispose])
//@ dispose-5
const s = new DisposableStack(); const log = []; s.use({ [Symbol.dispose]() { log.push('a') } }); s.adopt(1, (v) => log.push('b' + v)); s.defer(() => log.push('c')); show([s.disposed]); s.dispose(); show([log, s.disposed]); s.dispose()
//@ dispose-6
const s = new DisposableStack(); s.dispose(); s.use(null)
//@ dispose-7
const s = new DisposableStack(); s.defer(() => { throw new Error('x') }); s.defer(() => { throw new Error('y') }); try { s.dispose() } catch (e) { show([e.name, e.error.message, e.suppressed.message, e.message]) }
//@ dispose-8
const s = new DisposableStack(); s.use(1)
//@ dispose-9
const s = new DisposableStack(); s.use({})
//@ dispose-10
const s = new DisposableStack(); s.defer(() => 1); const t = s.move(); show([s.disposed, t.disposed, t instanceof DisposableStack])
//@ dispose-11
DisposableStack()
//@ dispose-12
const s = new AsyncDisposableStack(); const log = []; s.use({ async [Symbol.asyncDispose]() { log.push('a') } }); s.use({ [Symbol.dispose]() { log.push('s') } }); s.defer(async () => log.push('c')); s.disposeAsync().then((v) => show([log, v, s.disposed]))
//@ dispose-13
const s = new DisposableStack(); s.adopt(1, 2)
//@ dispose-14
const s = new DisposableStack(); s.defer(1)
//@ dispose-15
DisposableStack.prototype.dispose.call({})
//@ dispose-16
const s = new DisposableStack(); s.dispose(); s.move()
//@ dispose-17
const s = new DisposableStack(); s.dispose(); s.defer(() => 1)
//@ dispose-18
const s = new DisposableStack(); s.dispose(); s.adopt(1, () => 1)
//@ dispose-19
const s = new DisposableStack(); show(s.use(undefined)); show(s.use(null)); const o = { [Symbol.dispose]() {} }; show(s.use(o) === o); show(s.adopt(5, () => {}))
//@ dispose-20
const s = new DisposableStack(); s.use({ get [Symbol.dispose]() { return 5 } })
//@ dispose-21
const s = new AsyncDisposableStack(); s.use({ [Symbol.asyncDispose]: 5 })
//@ dispose-22
const s = new AsyncDisposableStack(); s.defer(() => { throw new Error('x') }); s.disposeAsync().catch((e) => show(e.message))
//@ dispose-23
const s = new AsyncDisposableStack(); s.dispose()
//@ dispose-24
show([Object.getOwnPropertyDescriptor(DisposableStack.prototype, 'disposed').get.name, DisposableStack.prototype.use.length, DisposableStack.prototype.adopt.length, AsyncDisposableStack.prototype.disposeAsync.length, DisposableStack.prototype[Symbol.dispose].name, AsyncDisposableStack.prototype[Symbol.asyncDispose].name])
//@ dispose-25
const s = new AsyncDisposableStack(); const log = []; s.use({ [Symbol.dispose]() { log.push('s'); return Promise.reject(1) } }); s.disposeAsync().then((v) => show([log, v]), (e) => show(['rej', e]))
//@ dispose-26
const s = new DisposableStack(); const log = []; s.defer(() => log.push(1)); s.dispose(); s.dispose(); show([log, String(s), Object.keys(s)])
//@ dispose-27
class S extends DisposableStack { x = 1 } const s = new S(); s.defer(() => 1); show([s.x, s instanceof DisposableStack, s.move() instanceof S])
//@ dispose-28
AsyncDisposableStack.prototype.disposeAsync.call(1).catch((e) => show(e.message))
//@ dispose-29
const s = new AsyncDisposableStack(); const order = []; s.defer(() => order.push('d')); s.disposeAsync().then(() => order.push('done')); Promise.resolve().then(() => order.push('t1')).then(() => order.push('t2')).then(() => order.push('t3')).then(() => show(order))
//@ dispose-30
const log = []; { using a = { [Symbol.dispose]() { log.push('a') } }; using b = { [Symbol.dispose]() { log.push('b') } }; log.push('body') } show(log)
//@ dispose-31
const log = []; async function f() { await using a = { async [Symbol.asyncDispose]() { log.push('a') } }; log.push('body') } f().then(() => show(log))
//@ dispose-32
{ using a = 1 }
//@ dispose-33
const log = []; try { using a = { [Symbol.dispose]() { throw new Error('d') } }; throw new Error('b') } catch (e) { show([e.name, e.error.message, e.suppressed.message]) }
//@ dispose-34
let using = 3; show(using)
//@ dispose-35
const log = []; function f() { using x = { [Symbol.dispose]() { log.push('x') } }; return 5 } show([f(), log])
//@ dispose-36
{ using a = null, b = undefined } show(1)
//@ dispose-37
const log = []; for (let i = 0; i < 2; i++) { using r = { [Symbol.dispose]() { log.push('d' + i) } }; if (i === 0) continue; log.push('b' + i) } show(log)
//@ dispose-38
const log = []; try { using a = { [Symbol.dispose]() { log.push('a') } }; throw new Error('t') } catch (e) { show([e.message, log]) }
//@ dispose-39
const log = []; try { { using a = { [Symbol.dispose]() { throw new Error('1') } }, b = { [Symbol.dispose]() { throw new Error('2') } } } } catch (e) { show([e.name, e.error.message, e.suppressed.message, e.suppressed.name]) }
//@ dispose-40
const log = []; async function f() { await using a = { [Symbol.dispose]() { log.push('sync') } }, n = null; log.push('body'); return 7 } f().then((v) => show([v, log]))
//@ dispose-41
async function f() { await using a = { async [Symbol.asyncDispose]() { throw new Error('ad') } } } f().catch((e) => show(e.message))
//@ dispose-42
const order = []; async function f() { { await using a = { [Symbol.asyncDispose]() { order.push('d') } } } order.push('after') } f(); Promise.resolve().then(() => order.push('t1')).then(() => order.push('t2')).then(() => show(order))
//@ dispose-43
{ using x = { [Symbol.dispose]() {} }; x = 2 }
//@ dispose-44
const o = { [Symbol.dispose]() { show(this === o) } }; { using x = o }
//@ dispose-45
function* g() { using r = { [Symbol.dispose]() { show('gen disposed') } }; yield 1; yield 2 } const it = g(); it.next(); it.return()
//@ dispose-46
const log = []; for (using x of [{ [Symbol.dispose]() { log.push(1) } }, { [Symbol.dispose]() { log.push(2) } }]) log.push('i'); show(log)
//@ dispose-47
const log = []; const mk = (n) => ({ [Symbol.dispose]() { log.push('d' + n) } }); for (using x of [mk(1), mk(2), mk(3)]) { if (x === undefined) break; log.push('b'); if (log.length > 3) break } show(log)
//@ dispose-48
const log = []; const mk = (n) => ({ n, [Symbol.dispose]() { log.push('d' + n) } }); for (using x of [mk(1), mk(2)]) { if (x.n === 1) continue; log.push('b' + x.n) } show(log)
//@ dispose-49
const log = []; async function f() { for (await using x of [{ async [Symbol.asyncDispose]() { log.push('a') } }, null]) log.push('i') } f().then(() => show(log))
//@ dispose-50
for (using x of [1]) {}
//@ dispose-51
const log = []; function f() { for (using x of [{ [Symbol.dispose]() { log.push('d') } }]) return 4 } show([f(), log])
//@ dispose-52
const log = []; try { for (using x of [{ [Symbol.dispose]() { log.push('d') } }]) throw new Error('t') } catch (e) { show([e.message, log]) }
//@ dispose-53
let using = [5]; for (using of [1, 2]) {} show(using)
