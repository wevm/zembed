//@ pos-null-field
null.x
//@ pos-chain
const a = { b: null }
 a.b.c
//@ pos-call-arg
const a = { b: null }
  text(a.b.c.d)
//@ pos-method-missing
const a = {}
 a.b()
//@ pos-set
const a = null
 a.b = 1
//@ pos-new
const a = {}
 new a.b()
//@ pos-paren
  ({}).x.y
//@ pos-paren-line2

  ({}).x.y
//@ pos-binary

  1 + {}.x.y
//@ pos-assign-rhs
const a = { b: {} }
 a.b.c = (1).x.y
//@ pos-call-args
const x = 1
function f() { throw new Error(1) }
  f(1, x)
//@ pos-call-binary
const x = 1
function f() { throw new Error(1) }
  f(1,
 x + 1)
//@ pos-elem-call
const a = {}
 a[0]()
//@ pos-multiline-chain
const a = {}
text(a
.x
.y)
//@ pos-ident-paren
  ((nope))
//@ pos-nested-frames
function inner() { return null.x }
function outer() { return inner() + 1 }
const run = () => outer()
run()
//@ pos-utf8
const s = 'héllo'; const t = 'wörld'; null.x
//@ pos-async-throw
async function f() { await null; throw new TypeError('late') }
await f()
//@ pos-comment
/* a */ null.x
//@ pos-comment-line2
1
/* a */ null.x
//@ pos-iife-frame-name
let v1 = ((x) => v0)(1)
//@ pos-iife-frame-name-nested
let v1 = ((x) => v0)({ k: 1, f: () => 2 })
//@ pos-field-initializer-start
class K { f = ((1)?.a)[1] }
new K()
//@ pos-field-initializer-before-first
const out = (x) => x
out((() => { class K { static n = (`t${(`t${([...true, null, 65] > 893)}-${1}`)}-${2}`) } })())
