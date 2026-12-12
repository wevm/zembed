//@ syn-let-eq
let = = 1
//@ syn-missing-paren
text((1 + 2)
//@ syn-missing-brace
if (true) { text(1)
//@ syn-unterminated-string
const s = 'abc
//@ syn-bad-token
const x = 1 @ 2
//@ syn-extra-paren
text(1))
//@ syn-await-in-fn
function f() { await 1 }
//@ syn-return-top
return 1
//@ syn-dup-let
let a = 1; let a = 2
//@ syn-const-no-init
const a
//@ syn-bad-assign
1 = 2
//@ syn-keyword-var
const if = 1
//@ syn-arrow-newline
const f = (a)
=> a
//@ syn-object
const o = { a: 1 b: 2 }
//@ syn-template
const t = `abc
//@ syn-regexp
const r = /(/
//@ syn-number
const n = 1.2.3
//@ syn-trailing-dot
text(a.)
//@ syn-import
import x from 'y'
//@ syn-class
class A {}
//@ syn-eof
const x = (
//@ syn-comma
text(1,,2)
//@ syn-break
break
//@ syn-continue-outside
continue
//@ syn-ts-type
const x: number = 1
//@ syn-colon
text(a ? b)
//@ syn-delete-ident
delete x
//@ syn-octal
const n = 0777
//@ syn-with
with (a) {}
//@ finally-break-30
for (const x of [1]) { try { break } finally { text('f') } } text('after')
//@ finally-break-31
function f() { for (const x of [1]) { try { break } finally { text('f') } } text('after') } f()
//@ finally-break-32
async function f() { for (const x of [1]) { try { await 1; break } finally { text('f') } } text('after') } await f()
//@ new-target-top
new.target
//@ new-target-arrow-top
const f = () => new.target
//@ new-target-bad
function f() { return new.foo }
//@ new-target-assign
function f() { new.target = 1 }
//@ try-block-lookahead
const out = []
try { const f = (a) => a + 1; out.push(f(1)) } catch (e) { out.push('no') }
try { let x = 1, y = 2; out.push(x + y) } finally { out.push('f') }
try { [1, 2].forEach((v) => out.push(v)) } catch { }
try { out.push(((a, b) => a * b)(3, 4)), out.push(async () => 1) } finally { }
text(out.map(String).join(' '))
//@ syn-escaped-keyword-reference
const x = n\u0075ll
//@ syn-escaped-keyword-binding
const bre\u0061k = 1
//@ for-comma-update
// A comma expression in a for update runs each part on every iteration.
let k = 0, n = 10
const seen = []
for (let i = 0; i < 3; i++, k += 2, n--) seen.push(i)
text(seen.join(), k, n)
//@ await-identifier
// Outside async code a script reads `await` as an identifier, except in a class static block.
// An arrow inside a static block reads it as an identifier again.
const run = (src) => { try { return String(new Function(src)()) } catch (e) { return e.name } }
const srcs = [
  'var await = 1; return await',
  'function await() { return 2 } return await()',
  'var await = 3; return (() => await)()',
  'var await = 4; let r; class C { static { r = (function () { return await })() } } return r',
  'class C { static { await } }',
  'class C { static { var await } }',
  'class C { static { (() => await)() } }',
  'var await = 5; class C { static x = await } return C.x',
  'async function f() { return () => { var await = 6; return await } } return "ok"',
  'await: for (;;) break await; return 7',
  'class C { static { await: 0 } }',
  'let r; class C { static { r = (function await(await) { return await })(8) } } return r',
]
for (const src of srcs) text(src + ' => ' + run(src))
//@ early-errors
// Each source is a SyntaxError before it runs, and each control beside it compiles and runs.
const run = (src) => { try { return String(new Function(src)()) } catch (e) { return e.name } }
const srcs = [
  'function f() { super.x }',
  'function* g(a = yield) {}',
  'function* g(a = () => 1) {} return "ok"',
  'async function f(a = await 1) {}',
  '(async function* await() {})',
  'return typeof async function* f() {}',
  'return { get a(x) {} }',
  'return { set a() {} }',
  'return Object.keys({ get a() {}, set a(v) {} }).join()',
  'class C { get a(x) {} }',
  'class C { static get [1](x) {} }',
  'return 1 ?? 2 || 3',
  'return 1 && 2 ?? 3',
  'return 1 ?? (2 || 3)',
  'return (null ?? 2) && 3',
  'return null ?? undefined ?? 4',
  'return null ?? 2 | 1',
  'var x = 1; return ({ this })',
  'return ({ true })',
  'return ({ default })',
  '"use strict"; var { yield } = {}',
  'var { default } = {}',
  'var x; ({ x } = { x: 5 }); return x',
  'return { __proto__: null, __proto__: null }',
  'return { __proto__: null, "__proto__": null }',
  'var __proto__ = 1; return Object.keys({ __proto__, __proto__: null }).join()',
  'var a, b; ({ __proto__: a, __proto__: b } = { __proto__: 9 }); return a === b',
  'return { async\n m() {} }',
  'return ({ async async })',
  'return typeof { async async() {} }.async',
  'var a = null; return a?.b`x`',
  'var a = null; return a?.b\n`x`',
  'return "\\u{1_F}"',
  'return "\\u{+41}"',
  'return "\\x+1"',
  'return "\\u{000041}"',
  'return /a\u2028/',
  'return 1 //\u2028 + 2',
  'return 1 //\r + 2',
  'return 1 //\n + 2',
  'a: a: 0',
  'a: { b: { a: 0 } }',
  'a: { } a: { } return "ok"',
  'class C { static { return } }',
  'class C { static { x: x: 0 } }',
  'while (false) class C {}',
  'if (true) async function f() {}',
  '"use strict"; a: let\nx = 1',
  'var async; for (async of [1]) ;',
  'var async, r = []; for (async in { k: 1 }) r.push(async); return r.join()',
  'switch (1) { default: default: }',
  'class C { static { using await = null } }',
  'class C { static { var { await } = {} } }',
]
for (const src of srcs) text(JSON.stringify(src) + ' => ' + run(src))
//@ syn-error-after-regexp-in-array
const r = [/\d/g, { k: /\w+/ }]
r.length++ --1
