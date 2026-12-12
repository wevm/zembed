const p = (...xs) => text(xs.map((x) => typeof x === 'string' ? x : JSON.stringify(x)).join(' | '))
//@ destr-swap
let a = 1, b = 2
;[a, b] = [b, a]
p(a, b)
//@ destr-assign-members
const o = {}
let x
;({ p: o.q, r: x = 5, ...o.rest } = { p: 1, s: 2 })
p(o, x)
//@ destr-assign-elements
const arr = [0, 0]
let i = 1
;[arr[i], arr[0] = 9] = [7]
p(arr)
//@ destr-assign-value
let a, b
const r = ([a, [b] = [3]] = [1])
p(a, b, r)
//@ destr-iterables
const [c1, , c3 = 9, ...rest] = 'héllo😀'
const [[k, v]] = new Map([[1, 2]])
const [s1, ...s2] = new Set([3, 4, 5])
p(c1, c3, rest, k, v, s1, s2)
//@ destr-not-iterable
1
const [x] = 5
//@ destr-undefined-iterable
1
let u
const [a] = (0, u)
//@ destr-null-object
1
let u
const { a } = u
//@ destr-default-throws
1
const { a: [x] = null.y } = {}
//@ destr-nested-defaults
const [[a] = [1], { b } = { b: 2 }, { c: [d] = [4] } = {}] = []
p(a, b, d)
//@ destr-initializer-position
1
const { a, b = 1 + 100 } = ({ 0: (('é')?.a).a })
//@ destr-assign-not-iterable
1
let a
;[a] = 5
//@ destr-params
function f({ a, b: [c] = [2] }, [d, ...e] = [4, 5]) { return [a, c, d, e] }
p(f({ a: 1 }), f({ a: 1, b: 'xy' }, 'zw'))
//@ destr-for-of
const out = []
for (const [k, { v = 0 }] of [['a', {}], ['b', { v: 2 }]]) out.push(k + v)
for (const { length } of ['ab', 'c']) out.push(length)
p(out)
