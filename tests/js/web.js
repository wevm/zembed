const show = (v) => text(JSON.stringify(v, (k, x) => typeof x === 'symbol' ? '@' + String(x) : x === undefined ? '<undefined>' : x))
//@ w1-1
show([btoa('hi'), atob('aGk='), btoa(''), atob(' aG k= '), btoa.length, atob.name])
//@ w1-2
btoa('日')
//@ w1-3
atob('a')
//@ w1-4
atob('*')
//@ w1-5
show([typeof Function.prototype, Function.prototype(), Function.prototype.length, Function.prototype.name, Object.getOwnPropertyNames(Function.prototype)])
//@ w1-6
function f() {} f.caller
//@ w1-7
function f() {} f.arguments
//@ w1-8
show(Object.getOwnPropertyNames(function () {}))
//@ w1-9
const e = {}; Error.captureStackTrace(e); show([typeof e.stack, e.stack.split('\n')[0]])
//@ w1-10
const e = new Error('x'); show([Object.getOwnPropertyNames(e), Object.getOwnPropertyDescriptor(Error.prototype, 'stack') !== undefined])
//@ w1-11
show([/a/gi.flags, /a/.source, /a/g.global, RegExp.prototype.global, RegExp.prototype.source, RegExp.prototype.flags, Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.name])
//@ w1-12
show(await Array.fromAsync([Promise.resolve(1), 2]))
//@ w1-13
show([JSON.stringify({ a: JSON.rawJSON('1e1000') }), JSON.isRawJSON(JSON.rawJSON('1')), JSON.isRawJSON({})])
//@ w1-14
show([Math.sumPrecise([1e20, 0.1, -1e20]), Math.sumPrecise([]), Math.sumPrecise([0.1, 0.2])])
//@ w1-15
const e = new Error('x'); show(e.stack)
//@ w1-16
class E extends Error {} const e = new E('m'); show([e.stack.split('\n')[0], e.name, String(e)])
//@ w1-17
show(performance.now() > 0)
//@ w1-18
show(new DOMException('m', 'AbortError').name)
//@ w1-19
try { atob('*') } catch (e) { show([e instanceof DOMException, e.name, e.code, e.message, Object.getOwnPropertyNames(e), String(e), e.stack]) }
//@ w1-20
show([Object.getOwnPropertyNames(DOMException), Object.getOwnPropertyNames(DOMException.prototype), DOMException.length, Object.getPrototypeOf(DOMException.prototype) === Error.prototype])
//@ w1-21
const d = new DOMException(); show([d.name, d.message, d.code, String(d), Object.getOwnPropertyNames(d), d.stack, DOMException.ABORT_ERR, new DOMException('x', 'NotFoundError').code])
//@ w1-22
show([Object.getOwnPropertyNames(performance), typeof performance.timeOrigin, Object.prototype.toString.call(performance), Object.getOwnPropertyNames(Object.getPrototypeOf(performance))])
//@ w1-23
const d = Object.getOwnPropertyDescriptor(Function.prototype, 'caller'); show([typeof d.get, d.get === d.set, d.get.name, d.get.length, d.enumerable, d.configurable, Object.getOwnPropertyDescriptor(Function.prototype, 'arguments').get === d.get])
//@ w1-24
show([Object.getOwnPropertyNames(Error), Object.getOwnPropertyNames(Error.prototype), Error.captureStackTrace.length])
//@ w1-25
const d = Object.getOwnPropertyDescriptor(Error.prototype, 'stack'); show([typeof d.get, typeof d.set, d.get.name, d.set.name, d.enumerable, d.configurable])
//@ w1-26
const d = Object.getOwnPropertyDescriptor(Error, 'stackTraceLimit'); show(d)
//@ w1-27
function f(n) { if (n === 0) throw new Error('deep'); return f(n - 1) } try { f(20) } catch (e) { show(e.stack.split('\n').length) }
//@ w1-28
Error.stackTraceLimit = 2; function f(n) { if (n === 0) throw new Error('deep'); return f(n - 1) } try { f(20) } catch (e) { show(e.stack) }
//@ w1-29
Error.stackTraceLimit = 0; show(new Error('x').stack)
//@ w1-30
const o = {}; function g() { Error.captureStackTrace(o, g) } function h() { g() } h(); show(o.stack)
//@ w1-31
const o = {}; Error.captureStackTrace(o); show([Object.getOwnPropertyDescriptor(o, 'stack')])
//@ w1-32
const e = new Error('x'); e.stack = 'mine'; show([e.stack, Object.getOwnPropertyNames(e)])
//@ w1-33
show(Object.getOwnPropertyNames(RegExp.prototype))
//@ w1-34
show([Array.fromAsync.length, Object.prototype.toString.call(Array.fromAsync([]))])
//@ w1-35
const r = JSON.rawJSON('"x"'); show([Object.getPrototypeOf(r), Object.isFrozen(r), Object.getOwnPropertyNames(r), r.rawJSON, JSON.stringify([r, { k: JSON.rawJSON('null') }])])
//@ w1-36
JSON.rawJSON('{}')
//@ w1-37
JSON.rawJSON(' 1')
//@ w1-38
JSON.rawJSON('')
//@ w1-39
show([Math.sumPrecise.length, Math.sumPrecise([-0]), Math.sumPrecise([-0, 0]), Math.sumPrecise([Infinity, 1]), Math.sumPrecise([1e308, 1e308]), Math.sumPrecise([1e308, 1e308, -1e308])])
//@ w1-40
Math.sumPrecise([1, '2'])
//@ w1-41
Math.sumPrecise(5)
//@ w1-42
show(Math.sumPrecise([Infinity, -Infinity]))
//@ w1-43
show([Object.getOwnPropertyNames(DOMException).slice(28), Object.getOwnPropertyNames(DOMException.prototype), Object.getOwnPropertyDescriptor(DOMException, 'ABORT_ERR'), DOMException.prototype.ABORT_ERR])
//@ w1-44
const g = Object.getOwnPropertyDescriptor(DOMException.prototype, 'name'); show([typeof g.get, g.get.name, g.set, g.enumerable, Object.prototype.toString.call(new DOMException()), new DOMException('m','X').code, new DOMException(1, 2).name, new DOMException(undefined, undefined).name])
//@ w1-45
show(Object.getOwnPropertyNames(DOMException).map(k => k + '=' + DOMException[k]).join(' '))
//@ w1-46
DOMException.prototype.name
//@ w1-47
DOMException('x')
//@ w1-48
show([Error.isError(new DOMException()), new DOMException() instanceof Error, Object.getOwnPropertyDescriptor(new DOMException(), 'stack')])
//@ w1-49
function f() { return new DOMException('m') } show(f().stack)
//@ w1-50
btoa(null)
//@ w1-51
show([btoa(undefined), btoa(123), atob(null), atob('YQ'), atob('YQ='), atob('Y Q = ='), btoa('\xff\xfe')])
//@ w1-52
atob('YQ=a')
//@ w1-53
atob('YR==')
//@ w1-54
atob('Y===')
//@ w1-55
atob()
//@ w1-56
const P = Function.prototype; show(['fileName','lineNumber','columnNumber'].map(k => { const d = Object.getOwnPropertyDescriptor(P, k); return [typeof d.get, d.get && d.get.name, typeof d.set, d.enumerable, d.configurable] }))
//@ w1-57
function f() {} show([f.fileName, f.lineNumber, f.columnNumber, Math.max.fileName, Math.max.lineNumber])
//@ w1-58
const g = () =>
  1
show([g.lineNumber, g.columnNumber, (function(){}).lineNumber])
//@ w1-59
class E extends Error { get name() { return 'X' } }; show(String(new E('m')))
//@ w1-60
show(Function.prototype.toString())
//@ w1-61
show([Object.getOwnPropertyNames(/a/g), /a/g.hasOwnProperty('source'), Object.getOwnPropertyDescriptor(/a/, 'flags')])
//@ w1-62
const d = Object.getOwnPropertyDescriptor(RegExp.prototype, 'global'); show([d.get.name, d.set, d.configurable, d.enumerable])
//@ w1-63
Object.getOwnPropertyDescriptor(RegExp.prototype, 'global').get.call({})
//@ w1-64
Object.getOwnPropertyDescriptor(RegExp.prototype, 'source').get.call({})
//@ w1-65
Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call(1)
//@ w1-66
show(Object.getOwnPropertyDescriptor(RegExp.prototype, 'flags').get.call({ global: 1, sticky: 0, hasIndices: true, unicodeSets: 1 }))
//@ w1-67
show([/a/v.unicodeSets, /a/dgimsuy.flags, String(RegExp.prototype), RegExp.prototype.toString()])
//@ w1-68
const r = /a/g; r.compile('b', 'i'); show([r.source, r.flags, r.lastIndex, r.compile.length, r.test('B')])
//@ w1-69
Error.prototype.stack
//@ w1-70
Object.getOwnPropertyDescriptor(Error.prototype, 'stack').set.call(Error.prototype, 'x')
//@ w1-71
const e = new Error(); e.stack = 5
//@ w1-72
const o = {}; Object.getOwnPropertyDescriptor(Error.prototype, 'stack').set.call(o, 'x'); show([Object.getOwnPropertyDescriptor(o, 'stack'), Object.getOwnPropertyDescriptor(Error.prototype, 'stack').get.call(o)])
//@ w1-73
Error.captureStackTrace(1)
//@ w1-74
show([Error.stackTraceLimit = 'abc', new Error().stack, Error.stackTraceLimit])
//@ w1-75
Error.stackTraceLimit = 1.9; function a() { throw new TypeError('t') } a()
//@ w1-76
Error.stackTraceLimit = -1; null.x
//@ w1-77
Error.stackTraceLimit = 1; [1].map(() => { throw new Error('x') })
//@ w1-78
show([new RegExp('a/b').source, new RegExp('a\nb').source, new RegExp('[/]').source, String(new RegExp('a/b')), new RegExp('').source, /x/gi.flags, new RegExp('a', 'yg').flags])
//@ w1-79
show([''[Symbol.iterator].name, [][Symbol.iterator].name, new Map()[Symbol.iterator].name])
//@ w1-80
show([Iterator.prototype[Symbol.iterator].name, String(''[Symbol.iterator])])
//@ w1-81
function f() {}; show(f.columnNumber)
//@ w1-82
  function f() {}; show(f.columnNumber)
//@ w1-83
null.x
//@ w1-84
const o = { get x() { return 1 }, set x(v) {}, async m() {}, *g() {}, async *ag() {}, ['c' + 1]() {} }; const d = Object.getOwnPropertyDescriptor(o, 'x'); show([String(d.get), String(d.set), String(o.m), String(o.g), String(o.ag), String(o.c1)])
//@ w1-85
class C { static s() {} get y() { return 2 } static async *z() {} #p() {} q() { return this.#p } } show([String(C.s), String(Object.getOwnPropertyDescriptor(C.prototype, 'y').get), String(C.z), String(new C().q())])
//@ w1-86
'' + DOMException.prototype
//@ w1-87
String(DOMException.prototype)
//@ w1-88
DOMException.prototype.toString()
//@ w1-89
`${DOMException.prototype}`
