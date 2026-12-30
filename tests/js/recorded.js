const p = (...xs) => text(xs.map((x) => { try { return typeof x === 'string' ? x : JSON.stringify(x) ?? String(x) } catch { return String(x) } }).join(' | '))
//@ param-pattern-names
for (const src of ['function f({ a }) { let a }', 'function f([a]) { const a = 1 }', 'function f({ b: [a] }) { let a }', 'function f({ a } = {}) { let a }', '(x = 1, { a }) => { let a }', 'function f({ a }) { var a }', 'function f({ a }) { { let a } }']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name, e.message) }
}
//= function f({ a }) { let a } | SyntaxError | invalid redefinition of parameter name
//= function f([a]) { const a = 1 } | SyntaxError | invalid redefinition of parameter name
//= function f({ b: [a] }) { let a } | SyntaxError | invalid redefinition of parameter name
//= function f({ a } = {}) { let a } | SyntaxError | invalid redefinition of parameter name
//= (x = 1, { a }) => { let a } | SyntaxError | invalid redefinition of parameter name
//= function f({ a }) { var a } | ok
//= function f({ a }) { { let a } } | ok
//@ await-arrow-heads
for (const src of ['async function f() { return (a = (b = (await) => 1) => 1) => 1 }', 'async function f() { return (a = (...await) => 1) => 1 }', 'async function f() { return (a = 1) => (await) => 1 }']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//= async function f() { return (a = (b = (await) => 1) => 1) => 1 } | SyntaxError
//= async function f() { return (a = (...await) => 1) => 1 } | SyntaxError
//= async function f() { return (a = 1) => (await) => 1 } | ok
//@ class-eval
for (const src of ['class eval {}', 'class arguments {}', '(class eval {})']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//= class eval {} | SyntaxError
//= class arguments {} | SyntaxError
//= (class eval {}) | SyntaxError
//@ decorator-order
const log = []
const d = (tag) => { log.push('eval ' + tag); return (v, ctx) => { log.push('apply ' + tag + ' ' + ctx.kind + ' ' + String(ctx.name)); ctx.addInitializer(function () { log.push('extra ' + tag + ' ' + String(ctx.name)) }) } }
@d('c1') @d('c2') class C {
  @d('f1') @d('f2') static sf = log.push('init sf')
  @d('m1') @d('m2') m() {}
  @d('s1') static s() {}
  @d('a1') accessor a = log.push('init a')
  @d('x1') x = log.push('init x')
  static { log.push('block') }
}
log.push('new')
new C()
p(log)
//= ["eval c1","eval c2","eval f1","eval f2","eval m1","eval m2","eval s1","eval a1","eval x1","apply s1 method s","apply m2 method m","apply m1 method m","apply a1 accessor a","apply f2 field sf","apply f1 field sf","apply x1 field x","apply c2 class C","apply c1 class C","extra s1 s","init sf","extra f2 sf","extra f1 sf","block","extra c2 C","extra c1 C","new","extra m2 m","extra m1 m","init a","extra a1 a","init x","extra x1 x"]
//@ decorator-context
const seen = []
const k = Symbol('k')
const grab = (v, ctx) => { seen.push([ctx.kind, typeof ctx.name === 'symbol' ? ctx.name.description : ctx.name, ctx.static, ctx.private, Object.keys(ctx).join(','), ctx.access === undefined ? '-' : Object.keys(ctx.access).join(',')]) }
const meta = (v, ctx) => { ctx.metadata.tag = (ctx.metadata.tag ?? '') + String(ctx.name) }
@meta class A { @grab [k]() {} @grab 7() {} @grab static #p = 1; @grab get g() { return 1 } @grab set g(v) {} @grab #m() {} @grab accessor #q }
@meta class B extends A { @meta x }
const d = Object.getOwnPropertyDescriptor(A, Symbol.metadata)
p(seen, A[Symbol.metadata].tag, B[Symbol.metadata].tag, Object.getPrototypeOf(B[Symbol.metadata]) === A[Symbol.metadata], d.writable, d.enumerable, d.configurable)
p(typeof Symbol.metadata, String(Symbol.metadata), class {}[Symbol.metadata])
//= [["method","k",false,false,"kind,access,static,private,name,addInitializer,metadata","get,has"],["method","7",false,false,"kind,access,static,private,name,addInitializer,metadata","get,has"],["getter","g",false,false,"kind,access,static,private,name,addInitializer,metadata","get,has"],["setter","g",false,false,"kind,access,static,private,name,addInitializer,metadata","set,has"],["method","#m",false,true,"kind,access,static,private,name,addInitializer,metadata","get,has"],["accessor","#q",false,true,"kind,access,static,private,name,addInitializer,metadata","get,set,has"],["field","#p",true,true,"kind,access,static,private,name,addInitializer,metadata","get,set,has"]] | A | AxB | true | true | true | true
//= symbol | Symbol(Symbol.metadata) | undefined
//@ decorator-access
let acc
const take = (v, ctx) => { acc = ctx.access }
class C {
  @take #x = 1
  @take accessor #y = 2
  @take static #z = 3
  @take #m() { return 'm' + this.#x }
  static make() { return new C() }
}
const o = C.make()
const tryIt = (f) => { try { return f() } catch (e) { return e.name } }
class D { @take #x = 5 }
const xa = acc
const dd = new D()
xa.set(dd, 6)
p(xa.get(new D()), xa.get(dd), xa.has(new D()), xa.has({}), tryIt(() => xa.get({})), tryIt(() => xa.set({}, 1)))
const getters = []
class E { @((v, ctx) => { getters.push(ctx.access) }) accessor y = 9; @((v, ctx) => { getters.push(ctx.access) }) z = 3 }
const e = new E()
getters[0].set(e, 10)
getters[1].set(e, 4)
p(getters[0].get(e), e.y, getters[1].get(e), e.z, getters[1].has(e), getters[1].has({}), 'z' in getters[1])
//= 5 | 6 | true | false | TypeError | TypeError
//= 10 | 10 | 4 | 4 | true | false | false
//@ decorator-replace
const swap = (v, ctx) => class extends v { static tag = 'swapped' }
@swap class C { static self() { return C } who() { return 'c' } }
p(C.tag, C.self() === C, new C().who(), C.name.length)
const twice = (v, ctx) => function () { return 2 * v.call(this) }
const inc = (v) => function () { return 1 + v.call(this) }
class M { @twice @inc m() { return 5 } @twice static s() { return 3 } @inc get g() { return 1 } }
p(new M().m(), M.s(), new M().g, Object.getOwnPropertyDescriptor(M.prototype, 'm').enumerable)
const wrap = ({ get, set }, ctx) => ({ get() { return 'got ' + get.call(this) }, set(v) { set.call(this, v * 2) }, init(v) { return v + 1 } })
class A { @wrap accessor a = 1; @wrap static accessor s = 10; @wrap accessor #p = 5; read() { return this.#p } }
const a = new A()
const before = a.a
a.a = 3
p(before, a.a, A.s, a.read(), typeof Object.getOwnPropertyDescriptor(A.prototype, 'a').get)
const field = (v, ctx) => function (x) { return [this.constructor.name, x] }
class F { @field f = 1; @field static g = 2; @field ['h' + 1] = 3 }
p(new F().f, F.g, new F().h1)
//= swapped | true | c | 0
//= 12 | 6 | 2 | false
//= got 2 | got 6 | got 11 | got 6 | function
//= ["F",1] | ["Function",2] | ["F",3]
//@ decorator-errors
const tryIt = (f) => { try { return f() } catch (e) { return e.name + ': ' + e.message } }
p(tryIt(() => { class C { @(() => 1) m() {} } }))
p(tryIt(() => { @(() => 1) class C {} }))
p(tryIt(() => { class C { @(() => 1) accessor a } }))
p(tryIt(() => { class C { @(() => 1) x } }))
let late
p(tryIt(() => { class C { @((v, ctx) => { late = ctx }) m() {} }; late.addInitializer(() => {}) }))
p(tryIt(() => { class C { @((v, ctx) => { ctx.addInitializer(1) }) m() {} } }))
for (const src of ['class C { @d constructor() {} }', 'class C { @d static {} }', 'class C { @d }', 'class C { @d[0] m() {} }', 'class C { @d.#x m() {} }', '@d function f() {}', '@d let x', 'class C { @(d) @d.e.f @d() @d.e() m() {} }', 'class C { accessor\n x }', 'class C { accessor = 1; accessor; static accessor }', 'class C { accessor *m() {} }', 'class C { accessor constructor }', 'class C { static accessor prototype }', 'class C { accessor #constructor }', 'x = @d class {}', 'class C { @d async m() {} @d *g() {} }']) {
  try { new Function('d', src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//= TypeError: method decorator must return a function or undefined
//= TypeError: class decorator must return a function or undefined
//= TypeError: accessor decorator must return an object or undefined
//= TypeError: field decorator must return a function or undefined
//= TypeError: addInitializer() called after the decoration
//= TypeError: initializer must be a function
//= class C { @d constructor() {} } | SyntaxError
//= class C { @d static {} } | SyntaxError
//= class C { @d } | SyntaxError
//= class C { @d[0] m() {} } | SyntaxError
//= class C { @d.#x m() {} } | SyntaxError
//= @d function f() {} | SyntaxError
//= @d let x | SyntaxError
//= class C { @(d) @d.e.f @d() @d.e() m() {} } | ok
//= class C { accessor
//=  x } | ok
//= class C { accessor = 1; accessor; static accessor } | ok
//= class C { accessor *m() {} } | SyntaxError
//= class C { accessor constructor } | SyntaxError
//= class C { static accessor prototype } | SyntaxError
//= class C { accessor #constructor } | SyntaxError
//= x = @d class {} | ok
//= class C { @d async m() {} @d *g() {} } | ok
//@ decorator-accessor-plain
class C { accessor a = 1; static accessor s = 'S'; accessor ['b' + 1] = 2; accessor #c = 3; static accessor #t = 4; c() { return [this.#c, C.#t] } setC(v) { this.#c = v } }
const x = new C(), y = new C()
x.a = 10
x.setC(30)
p(x.a, y.a, C.s, x.b1, x.c(), y.c(), Object.keys(x), Object.getOwnPropertyNames(C.prototype))
const dsc = Object.getOwnPropertyDescriptor(C.prototype, 'a')
p(typeof dsc.get, typeof dsc.set, dsc.enumerable, dsc.configurable, dsc.get.name, dsc.set.name, dsc.set.length)
class D { accessor = 1; static accessor; accessor
  z = 2 }
p(new D().accessor, D.accessor, new D().z)
//= 10 | 1 | S | 2 | [30,4] | [3,4] | [] | ["constructor","a","b1","c","setC"]
//= function | function | false | true | get a | set a | 1
//= undefined | undefined | 2
//@ decorator-spec
// Expected lines come from the decorators proposal by hand. djs prints a TypeError on the first
// line, passes the later `m` on the second, lets the decorated elements win on the third, and
// shares one access object between stacked decorators on the last.
const tryIt = (f) => { try { return f() } catch (e) { return e.name } }
p(tryIt(() => { class C { @((_, c) => c.addInitializer(function () { this.#m() })) static #m() {} }; return 'static private' }))
let got
class E { @((v) => { got = v }) m() { return 1 } m() { return 2 } }
p(got(), new E().m())
const wrap = (v) => function () { return 'w' + v.call(this) }
class C { @wrap m() { return 1 } m() { return 2 } @wrap n() { return 3 } }
class D { m() { return 1 } @wrap m() { return 2 } @wrap get g() { return 1 } set g(v) {} @wrap accessor a = 5; a() { return 'm' } }
const d = new D()
p(new C().m(), new C().n(), d.m(), d.g, typeof Object.getOwnPropertyDescriptor(D.prototype, 'g').set, typeof d.a)
class S { accessor x }
p(Object.getOwnPropertyDescriptor(S.prototype, 'x').set.call(new S(), 7))
class F { @(() => Object.assign(function () {}, { get() { return 42 } })) accessor a = 1 }
p(new F().a)
const seen = []
const strip = (v, ctx) => { seen.push(typeof ctx.access.get); delete ctx.access.get }
class G { @strip @strip m() {} }
p(seen)
//= static private
//= 1 | 2
//= 2 | w3 | w2 | w1 | function | function
//= undefined
//= 42
//= ["function","function"]
//@ decorator-calls
const tryIt = (f) => { try { return f() } catch (e) { return e.name + ': ' + e.message } }
p(tryIt(() => { class C { @(() => {}) accessor x = 1; set x(v) { this.result = v } }; const c = new C(); c.x = 5; return c.result }))
p(tryIt(() => { class C { set x(v) {} @(() => ({ set(v) { this.y = v } })) accessor x = 1 }; const c = new C(); c.x = 3; return c.y }))
p(tryIt(() => { const d = () => {}; d.call = null; class C { @d m() {} }; return 'ok' }))
p(tryIt(() => { class C { @({ call() {} }) m() {} }; return 'accepted' }))
const obj = { tag: 'o', decorate(v) { const self = this; return function () { return self && self.tag } } }
class C { @(obj.decorate) m() {} @(obj['decorate']) k() {} @obj.decorate n() {} @((0, obj.decorate)) q() {} }
p(new C().m(), new C().k(), new C().n(), new C().q())
//= 5
//= 3
//= ok
//= TypeError: not a function
//= o | o | o | undefined
//@ await-field-initializer
// Test262 staging/sm/fields/await-identifier-script.js and Node accept await as a field
// initializer identifier in script code, even within an async function.
for (const src of ['async function f() { class C { x = await } }', 'function f() { class C { x = await } }']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//= async function f() { class C { x = await } } | ok
//= function f() { class C { x = await } } | ok
//@ helper-return-before-start
let h; const src = { __proto__: Iterator.prototype, next() { p('next'); return { done: true } }, return() { p('return', h.next()); return {} } }
for (const m of ['map', 'filter', 'flatMap']) { h = src[m]((x) => x); p(m, h.return()) }
h = src.take(1); p('take', h.return())
//= return | {"done":true}
//= map | {"done":true}
//= return | {"done":true}
//= filter | {"done":true}
//= return | {"done":true}
//= flatMap | {"done":true}
//= return | {"done":true}
//= take | {"done":true}
//@ iterator-from-wrapper
let i = 0; const plain = { next() { return { done: i > 2, value: i++ } }, return() { p('return'); return { value: 'r', done: true } } }
const w = Iterator.from(plain); p(Object.getPrototypeOf(w) === Iterator.prototype, w instanceof Iterator)
p(w.next(), w.return())
p(Iterator.from({ next() { return { done: true } } }).return())
try { Object.getPrototypeOf(w).next.call({}) } catch (e) { p(e.name) }
//= false | true
//= return
//= {"done":false,"value":0} | {"value":"r","done":true}
//= {"done":true}
//= TypeError
//@ iterator-prototype-accessors
const d = Object.getOwnPropertyDescriptor(Iterator.prototype, 'constructor'); const t = Object.getOwnPropertyDescriptor(Iterator.prototype, Symbol.toStringTag)
p(typeof d.get, typeof d.set, d.get.name, d.set.name, t.get.name, t.set.name, Iterator.prototype.constructor === Iterator, Iterator.prototype[Symbol.toStringTag])
const o = Object.create(Iterator.prototype); o.constructor = 1; o[Symbol.toStringTag] = 'X'; p(Object.hasOwn(o, 'constructor'), o.constructor, String(o), Object.prototype.toString.call(o))
try { Iterator.prototype.constructor = 1 } catch (e) { p(e.name) }
let closed = 0; const disposable = { __proto__: Iterator.prototype, return() { closed++ } }; p(disposable[Symbol.dispose](), closed, Iterator.prototype[Symbol.dispose].name)
p(String({ get [Symbol.toStringTag]() { return 'G' } }), Object.prototype.toString.call(Object.create(new Proxy({}, { get: (t, k) => k === Symbol.toStringTag ? 'P' : undefined }))))
p(Object.prototype.toString.call(new Proxy([], {})), Object.prototype.toString.call(new Proxy(function () {}, {})), `${{ get [Symbol.toStringTag]() { return 'T' } }}`)
//= function | function | get constructor | set constructor | get [Symbol.toStringTag] | set [Symbol.toStringTag] | true | Iterator
//= true | 1 | [object X] | [object X]
//= TypeError
//= undefined | 1 | [Symbol.dispose]
//= [object G] | [object P]
//= [object Array] | [object Function] | [object T]
//@ weak-symbol-keys
const wm = new WeakMap(); const ws = new WeakSet(); const syms = []
for (let i = 0; i < 100; i++) { const s = Symbol(String(i)); syms.push(s); wm.set(s, { i }); ws.add(s) }
for (let i = 0; i < 2000; i++) { const s = Symbol(); wm.set(s, { s }) }
let junk = 0; for (let i = 0; i < 300000; i++) junk += [i, { i }].length
let ok = 0; for (const s of syms) if (wm.get(s).i === Number(s.description) && ws.has(s)) ok++
p(ok)
for (const k of [Symbol.for('x'), Symbol.iterator, 1, null]) { try { wm.set(k, 1); p(String(k), 'ok') } catch (e) { p(String(k), e.name) } }
//= 100
//= Symbol(x) | TypeError
//= Symbol(Symbol.iterator) | ok
//= 1 | TypeError
//= null | TypeError
//@ setter-rest-parameter
// quickjs-ng accepts a rest parameter in a setter, which ECMA-262 15.4.1 refuses, as djs does.
for (const src of ['return { set a(...x) {} }', 'class C { set a(...x) {} }', 'return { set a(x, y) {} }', 'return { set a(x = 1) {} }.a']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
//= return { set a(...x) {} } | SyntaxError
//= class C { set a(...x) {} } | SyntaxError
//= return { set a(x, y) {} } | SyntaxError
//= return { set a(x = 1) {} }.a | ok
//@ record-labels
const labelled = []
const spans = [[0, 1200], [4294967000, 4294967400], [-150, 150], [0.5, 300.5], [-0, 300]]
for (const [start, end] of spans) {
  const rows = []
  for (let i = start; i < end; i++) rows.push({ v: 'p' + i, w: i })
  labelled.push(rows)
}
const [counts, wide, signed, halves, zero] = labelled
p(counts[0].v, counts[9].v, counts[10].v, counts[99].v, counts[100].v, counts[999].v, counts[1000].v, counts[1199].v)
p(wide[294].v, wide[295].v, wide[296].v, wide[399].v)
p(signed[148].v, signed[149].v, signed[150].v, signed[151].v, halves[299].v, zero[0].v, zero[299].v)
//= p0 | p9 | p10 | p99 | p100 | p999 | p1000 | p1199
//= p4294967294 | p4294967295 | p4294967296 | p4294967399
//= p-2 | p-1 | p0 | p1 | p299.5 | p0 | p299
//@ for-head-brackets
// A closing bracket with no opener ends the head's scan, and a bracket or quote inside a regular
// expression is not one (ECMA-262 12.9.5).
for (const src of ['for (]', 'for (}', 'for (a ]', 'for ((]}', 'for (let x = ]', 'for (var x = };;) {}']) {
  try { new Function(src); p(src, 'ok') } catch (e) { p(src, e.name) }
}
const marks = {}
let turns = 0
for (/]/.exec(''); turns < 2; turns++);
for (var brace = /}/.source, quote = /'/.source; turns < 4; turns++);
for (marks[/]/.source] of [1]);
for (marks[/[}\]"]/.source] in { k: 1 });
for (/]/.lastIndex of [5]) turns++
for (marks[turns-- / 5 + ']'] of [2]);
p(brace, quote, turns, marks)
//= for (] | SyntaxError
//= for (} | SyntaxError
//= for (a ] | SyntaxError
//= for ((]} | SyntaxError
//= for (let x = ] | SyntaxError
//= for (var x = };;) {} | SyntaxError
//= } | ' | 4 | {"]":1,"[}\\]\"]":"k","1]":2}
//@ regexp-zero-repeat-groups
// A group repeated zero times matches nothing and stays undefined (ECMA-262 22.2.2.3.1), and it
// still counts as a group beside a pattern that is one repetition.
for (const r of [/(x){0}a+/, /a+(x){0}/, /(x){0,0}?(y){0}[a-c]{2,3}/, /(?:(x)y){0}a+/, /(?=(x)){0}a+/, /(?!(x)){0}a+/, /(?<n>x){0}a+/d]) {
  const m = r.exec('baaa')
  p(String(r), m.index, m[0], m.length, m.slice(1).every((g) => g === undefined))
}
p('baaXa'.replace(/(x){0}a+/g, '[$1$&]'), 'baaXa'.split(/(x){0}a+/).map(String).join())
p([...'baaXa'.matchAll(/(x){0}a+/g)].map((m) => m[0] + m[1]), /(x){0}a+/.exec('b'))
//= /(x){0}a+/ | 1 | aaa | 2 | true
//= /a+(x){0}/ | 1 | aaa | 2 | true
//= /(x){0,0}?(y){0}[a-c]{2,3}/ | 0 | baa | 3 | true
//= /(?:(x)y){0}a+/ | 1 | aaa | 2 | true
//= /(?=(x)){0}a+/ | 1 | aaa | 2 | true
//= /(?!(x)){0}a+/ | 1 | aaa | 2 | true
//= /(?<n>x){0}a+/d | 1 | aaa | 2 | true
//= b[aa]X[a] | b,undefined,X,undefined,
//= ["aaundefined","aundefined"] | null
//@ stack-trace-limit-symbol-bigint
// A symbol or bigint limit is no number, so a trace holds no line, as with `undefined`.
for (const limit of [1n, Symbol('s'), Object(1n), Object(Symbol('s')), undefined]) {
  Error.stackTraceLimit = limit
  const target = {}
  Error.captureStackTrace(target)
  try { null.x } catch (e) { p(e.name, e.stack, new Error('m').stack, target.stack, Error.stackTraceLimit === limit) }
}
Error.stackTraceLimit = '1'
p(new Error('m').stack.split('\n').length)
//= TypeError |  |  |  | true
//= TypeError |  |  |  | true
//= TypeError |  |  |  | true
//= TypeError |  |  |  | true
//= TypeError |  |  |  | true
//= 2
//@ catch-block-functions
// A catch clause enters with the exception on the stack, under the functions its block hoists.
for (const f of [
  () => { try {} catch (e) { function p() {} } },
  () => { try {} catch { function p() {} } },
  () => { try { throw 1 } catch (e) { return q(); function q() { return e } } },
  () => { try { throw 2 } catch { return q(); function q() { return 'q' } } },
  () => { try { throw { a: 3 } } catch ({ a }) { return q() + r(); function q() { return a } function r() { return 'r' } } },
  () => { try { throw 4 } catch (e) { try { throw 5 } catch (d) { return q(); function q() { return [e, d] } } } },
]) p(String(f()))
//= undefined
//= undefined
//= 1
//= q
//= 3r
//= 4,5
//@ divide-after-update-and-names
// A `/` divides after a postfix update, a private name, a template and a name that is a keyword
// elsewhere, in code the parser skips before it compiles it. After a prefix update it starts a regular expression.
class Half {
  #n = 4
  run() { let a; try { a = this.#n / 2 } finally {} const o = {}; for (o[this.#n / 2] of [a]); return o }
}
const names = { if: 6, with: (x) => x }
const got = []
let i = 4, t
try { got.push(i++ / 2) } catch {}
try { got.push(i-- / 5); t = 1 } finally {}
for (; i < 6; t = i++ / 2);
got.push(t, ((a = i++ / 2) => a)(), `${i-- / 7}`)
try { got.push(names.if / 2, names?.if / 3, names.with(8) / 2) } catch {}
for (names[names.if / 2] of ['three']);
try { t = 1
++/]}/.lastIndex } catch {}
for (names[`${8}` / 2] of ['four']);
const sloppy = new Function('public', 'let [r = public / 2] = []; try { return r + public / 4 } finally {}')
p(got, i, t, names[3], names[4], sloppy(8), new Half().run())
//= [2,1,2.5,3,"1",3,2,4] | 6 | 1 | three | four | 6 | {"2":2}
//@ pattern-default-regexps
// A bracket or quote inside a regular expression does not end a pattern, and `/` still divides.
let a, b, c
const seen = []
;[a = /]/, { b = /}"/ }] = [undefined, {}]; seen.push(a.source, b.source)
;[[a = /[)\]]/]] = [[]]; seen.push(a.source)
;[a = function () { if (1) /]/.test(''); return 'f' }] = []; seen.push(a())
for (const [x = /]/] of [[]]) seen.push(x.source)
for (var { y = /}/ } of [{}]) seen.push(y.source)
seen.push((([x = /]/]) => x.source)([]), (function ({ x = /}/ }) { return x.source })({}))
let n = { if: 4 }
;[a = n.if / 2, b = {} / 2, c = 8 / a] = []
for ([{} / 2, n][1].k of [1]);
p(seen, a, String(b), c, n)
//= ["]","}\"","[)\\]]","f","]","}","]","}"] | 2 | NaN | 4 | {"if":4,"k":1}
//@ array-element-prototypes
// An array element holds its prototype like any object, across the collections the garbage forces.
const rows = [{ y: 1 }]
Object.setPrototypeOf(rows[0], { x: 41 })
for (let i = 0; i < 40; i++) rows.push({ __proto__: { x: 42 + i }, y: i })
let last
for (let i = 0; i < 40000; i++) last = [i, { k: 'v' + i }, [i]]
p(rows.every((o, i) => o.x === 41 + i), Object.getPrototypeOf(rows[40]), last)
//= true | {"x":81} | [39999,{"k":"v39999"},[39999]]
