const p = (...xs) => text(xs.map((x) => { try { return typeof x === 'string' ? x : JSON.stringify(x) ?? String(x) } catch { return String(x) } }).join(' | '));
const bad = (t) => { try { p(JSON.stringify(t), 'ok', JSON.parse(t)) } catch (e) { p(JSON.stringify(t), e.name, e.message) } }
//@ json-parse-tokens
for (const t of ['[1,]', '[,1]', '[1,,2]', '{,}', '{"a"}', '{"a" 1}', '{"a":}', '{a:1}', "{'a':1}", "'a'", '[1 2]', '{"a":1 "b":2}', '{"a":1,,"b":2}', ':', ',', ']', '}', '[}', '{]']) bad(t)
//@ json-parse-literals
for (const t of ['tru', 'true1', 'truex', 'nul', 'NaN', 'Infinity', '-Infinity', 'undefined', 'True', 'null null', '[true false]', '_x', '$y', 'a'.repeat(300)]) bad(t)
//@ json-parse-numbers
for (const t of ['01', '-01', '00', '-0', '0', '+1', '.5', '1.', '1.e5', '-', '- 1', '-a', '1e', '1e+', '1E-', '1e5', '1E+2', '2.5e-3', '0x10', '[0x10]', '1_000', '123456789012345678901234567890', '0.1e400', '-1e400', '1.5.5', '[-]', '[01]', '{"a":-}']) bad(t)
//@ json-parse-strings
for (const t of ['"abc', '"\\x"', '"\\', '"\\u12"', '"\\u12', '"\\uZZZZ"', '"\\u00e9"', '"\\uD83D\\uDE00"', '"\\uD83D"', '"\\uDE00x"', '"\\/\\b\\f\\n\\r\\t\\"\\\\"', '"a\tb"', '"a\nb"', '"\u0000"', '"\u001f"', '"\u007f"', '"é😀"', '"\\a"', '"\\U0041"', '"\\u004G"']) bad(t)
//@ json-parse-end
for (const t of ['1 2', '"a" "b"', '{} {}', '[] x', '1 -', '1 01', '1 "\\x"', '1 é', 'é', '😀', '\u00a0 1', '\ud800', '1 \ud800', '']) bad(t)
//@ json-parse-whitespace
for (const t of [' \t\n\r1 \t\n\r', '\f1', '\v1', '1\f', '\u00a01', '\u20281', '\ufeff1', '[\n1\n,\n2\n]', '/* c */1', '1 // c']) bad(t)
//@ json-parse-positions
for (const t of ['\n\n[1,]x', '[\n1\n2]', '[\r\n1\r\n2]', '[\r1\r2]', '\n[1 2]', '\n\n{"a" 1}', '{\n"a":\n1\n"b"}', '["é", 1 2]', '["😀", 1 2]', '["\u0800", 1 2]', '"é\\x"', '\n"\\x"', '\r\n\r\n  "\u0001"', '[\n\n01]', '{"é":1,"b"2}', '\n\n\n\n1.']) bad(t)
//@ json-parse-independence
const document = ' '.repeat(1024) + '[{"a":1,"a":2,"b":[{},[],null,"Ā"]},-0]'
const first = JSON.parse(document)
const second = JSON.parse(document)
first[0].b.length = 0
second[0].a = 4
second[0].b[0].edited = true
const third = JSON.parse(document)
third[0].b[1].push(7)
p(first, second, third, 1 / third[1], JSON.parse(document))
//@ json-parse-nesting
for (const n of [1, 10, 1000]) {
  const v = JSON.parse('['.repeat(n) + '1' + ']'.repeat(n))
  let d = 0
  let x = v
  while (Array.isArray(x)) { x = x[0]; d++ }
  p(n, d, x)
}
bad('['.repeat(100000) + ']'.repeat(100000))
bad('{"a":'.repeat(100000))
bad('[[[[[[[[[[')
bad('{"a":{"b":[1,{"c":')
bad('[[1,[2,[3]],4')
//@ json-parse-keys
const o = JSON.parse('{"__proto__":{"x":1},"a":1,"a":2,"b":3,"2":"two","1":"one","":0}')
p(Object.keys(o), o.a, o.x, Object.getPrototypeOf(o) === Object.prototype, o['__proto__'], o[''])
const d = JSON.parse('{"a":1,"b":2,"a":3}')
p(Object.keys(d), d.a, JSON.stringify(d))
p(JSON.parse('{"constructor":1}').constructor, JSON.parse('[{"toString":1}]')[0].toString)
//@ json-parse-values
p(JSON.parse('[1,"2",{"a":null},[],{},true,false,-0,1e2]'), Object.is(JSON.parse('-0'), -0), JSON.parse(' "x" '), JSON.parse('"\\u0041\\u00e9"'))
p(JSON.parse(1), JSON.parse(true), JSON.parse(null), JSON.parse('"\\ud83d\\ude00"').length, JSON.parse('"\\ud83d\\ude00"') === '😀')
p(JSON.parse('1.7976931348623157e308'), JSON.parse('5e-324'), JSON.parse('0.1'), JSON.parse('123456789012345678901234567890'))
bad(undefined)
bad({})
//@ json-stringify-tojson
const t1 = { a: 1, toJSON(k) { return 'key:' + k } }
p(JSON.stringify(t1), JSON.stringify({ x: t1, y: [t1] }), JSON.stringify([t1, t1]))
p(JSON.stringify({ toJSON() { return undefined } }), JSON.stringify([{ toJSON() { return undefined } }]), JSON.stringify({ a: { toJSON() { return undefined } }, b: 1 }))
p(JSON.stringify({ toJSON() { return { nested: { toJSON() { return [1, 2] } } } } }))
p(JSON.stringify({ toJSON() { return this.v * 2 }, v: 21 }), JSON.stringify({ toJSON: 5, a: 1 }), JSON.stringify({ toJSON() { return () => 1 } }))
const proto = { toJSON() { return { px: this.x } } }
const mkP = (x) => Object.assign(Object.create(proto), { x })
p(JSON.stringify([mkP(1), { p: mkP(2) }], null, 2))
//@ json-stringify-tojson-order
const log = []
const mk = (n) => ({ toJSON(k) { log.push(n + '@' + k); return n } })
p(JSON.stringify({ a: mk('A'), b: [mk('B0'), mk('B1')], c: { d: mk('D') } }), log.join(','))
//@ json-stringify-date
const dt = new Date(0)
p(JSON.stringify(dt), JSON.stringify({ d: dt }), JSON.stringify([new Date(NaN)]), JSON.stringify({ d: dt, f() {} }, null, 1))
const custom = new Date(0)
custom.toJSON = function () { return 'custom' }
p(JSON.stringify([custom, dt]))
p(JSON.stringify({ d: dt }, (k, v) => (k === 'd' ? typeof v + ':' + v : v)))
//@ json-stringify-replacer
p(JSON.stringify({ a: 1, b: 'x', c: [1, 2] }, (k, v) => (typeof v === 'number' ? v * 10 : v)))
p(JSON.stringify({ a: 1, b: 2 }, (k, v) => (k === 'a' ? undefined : v)), JSON.stringify([1, 2, 3], (k, v) => (k === '1' ? undefined : v)))
p(JSON.stringify(5, (k, v) => (k === '' ? [k, v] : v)), JSON.stringify('s', (k, v) => undefined), JSON.stringify({ a: 1 }, (k, v) => (k === '' ? 'root' : v)))
p(JSON.stringify({ a: { b: 1 } }, function (k, v) { return k === 'b' ? Object.keys(this).join() : v }))
p(JSON.stringify({ a: 1, b: () => 1, c: undefined }, (k, v) => (typeof v === 'function' ? 'fn' : v === undefined ? 'u' : v)))
//@ json-stringify-replacer-calls
const calls = []
JSON.stringify({ a: [1, { b: 2 }], c: 'x' }, function (k, v) { calls.push(JSON.stringify(k) + ':' + typeof v + ':' + Array.isArray(this)); return v })
p(calls.join(' '))
const order = []
JSON.stringify({ x: { toJSON(k) { order.push('toJSON ' + k); return 7 } } }, (k, v) => { order.push('rep ' + k + ' ' + v); return v })
p(order.join(', '))
//@ json-stringify-replacer-array
p(JSON.stringify({ a: 1, b: 2, c: 3 }, ['c', 'a']), JSON.stringify({ a: 1, b: 2 }, ['a', 'a', 'b', 'a']), JSON.stringify({ 1: 'one', a: 2 }, [1, 'a']))
p(JSON.stringify({ a: 1, true: 2, null: 3 }, [true, null, {}, 'a']), JSON.stringify({ a: { a: 1, b: 2 }, b: 3 }, ['a']), JSON.stringify([{ a: 1, b: 2 }], ['b']))
p(JSON.stringify({ a: 1, b: 2 }, [new String('b'), new Number(1)]), JSON.stringify({ a: 1 }, []), JSON.stringify({ a: 1, z: undefined }, ['z', 'a', 'q']))
//@ json-stringify-gap
p(JSON.stringify({ a: [1, { b: 2 }], c: {} , d: [] }, null, 2))
p(JSON.stringify([1, [2]], null, '--'), JSON.stringify({ a: 1 }, null, 'abcdefghijklmn'), JSON.stringify({ a: 1 }, null, 20))
p(JSON.stringify({ a: 1 }, null, 0), JSON.stringify({ a: 1 }, null, -3), JSON.stringify({ a: 1 }, null, 3.9), JSON.stringify({ a: 1 }, null, ''), JSON.stringify({ a: 1 }, null, true))
p(JSON.stringify({ a: 1 }, null, new Number(2)), JSON.stringify({ a: 1 }, null, new String('*')), JSON.stringify({ a: 1 }, null, NaN), JSON.stringify([1], null, Infinity))
p(JSON.stringify({ a: [1, { toJSON() { return { z: 1 } } }] }, null, 2), JSON.stringify({ a: 1, b: [2] }, (k, v) => v, '\t'))
p(JSON.stringify({ a: undefined, b: () => 1 }, null, 2), JSON.stringify([undefined], (k, v) => v, 2))
p(JSON.stringify({ a: [], b: {}, c: [{}], d: { e: undefined } }, (k, v) => v, 2), JSON.stringify([[], {}], (k, v) => v, '..'))
//@ json-stringify-holes
const h = [1, , 3]
h.length = 5
p(JSON.stringify(h), JSON.stringify(h, (k, v) => v), JSON.stringify(h, (k, v) => (v === undefined ? 'hole:' + k : v)))
p(JSON.stringify(new Array(2)), JSON.stringify([, ], null, 1))
//@ json-stringify-boxes
p(JSON.stringify(new Number(3)), JSON.stringify(new String('s')), JSON.stringify(new Boolean(false)), JSON.stringify([new Number(1), new String('2'), new Boolean(true)]))
p(JSON.stringify({ n: new Number(1) }, (k, v) => v))
//@ json-stringify-circular
const c = { a: 1 }
c.self = c
for (const f of [() => JSON.stringify(c), () => JSON.stringify([c]), () => JSON.stringify(c, (k, v) => v), () => JSON.stringify({ toJSON() { return c } })]) {
  try { p(f()) } catch (e) { p(e.name, e.message) }
}
const arr = [1]
arr.push(arr)
try { JSON.stringify(arr, null, 2) } catch (e) { p(e.name, e.message) }
const shared = { s: 1 }
p(JSON.stringify({ a: shared, b: shared, c: [shared, shared] }), JSON.stringify({ a: shared, b: shared }, (k, v) => v))
//@ json-stringify-undefined
p(JSON.stringify(undefined) === undefined, JSON.stringify(() => 1) === undefined, JSON.stringify({ toJSON() {} }) === undefined, JSON.stringify(1, () => undefined) === undefined)
p(JSON.stringify([undefined, () => 1, NaN, -Infinity, -0]), JSON.stringify({ a: undefined, b: NaN }, (k, v) => v), JSON.stringify(null), JSON.stringify(true))
//@ json-stringify-own-props
const hid = { a: 1, b: 2 }
Object.defineProperty(hid, 'h', { value: 3, enumerable: false })
hid[Symbol('s')] = 4
hid.c = 5
delete hid.b
hid.b = 6
p(JSON.stringify(hid), JSON.stringify({ z: 1, 10: 'ten', 2: 'two', y: 2 }))
const acc = { a: 1, get g() { return this.a + 1 } }
p(JSON.stringify(acc), JSON.stringify(Object.defineProperty({ x: 1 }, 'x', { enumerable: false })))
p(JSON.stringify([{ n: 1, m: { k: [2, { j: 3 }] } }, { n: 4 }]), JSON.stringify({ i: -7, f: 0.5, e: 1e21, s: 2 ** 53 }))
//@ json-stringify-errors
try { JSON.stringify({ toJSON() { throw new Error('boom') } }) } catch (e) { p(e.name, e.message) }
try { JSON.stringify({ a: 1 }, () => { throw new TypeError('rep') }) } catch (e) { p(e.name, e.message) }
let deep = []
for (let i = 0; i < 5000; i++) deep = [deep]
try { JSON.stringify(deep) } catch (e) { p(e.name, e.message) }
try { JSON.stringify(deep, (k, v) => v) } catch (e) { p(e.name, e.message) }
//@ json-stringify-strings
p(JSON.stringify('a"b\\c\n\r\t\b\f\u0001\u001f\u007f'), JSON.stringify('\ud800'), JSON.stringify('\udc00x'), JSON.stringify('😀'), JSON.stringify('é\u2028'))
p(JSON.stringify({ 'k"ey': 1, 'é': 2, '\n': 3 }), JSON.stringify({ 'k"ey': 1 }, (k, v) => v), JSON.stringify(['\ud800'], (k, v) => v))
//@ json-stringify-meta
p(JSON.stringify.length, JSON.stringify.name, JSON.parse.length, JSON.parse.name, typeof JSON.stringify)
p(JSON.stringify({ a: [{ b: 1 }] }, function (k, v) { return v }, 1) === JSON.stringify({ a: [{ b: 1 }] }, null, 1))
//@ json-roundtrip
const big = { s: 'x\u00e9\ud83d\ude00', n: [0, -1.5, 1e21, 1e-7], b: [true, false, null], o: { '': { ' ': 1 } } }
const text1 = JSON.stringify(big)
p(text1, JSON.stringify(JSON.parse(text1)) === text1, JSON.stringify(JSON.parse(JSON.stringify(big, null, 3))) === text1)
//@ json-key-prediction
const rows = JSON.parse('[{"ab":1,"cd":2},{"ab":3,"ce":4},{"cd":5,"ab":6,"\\u0061b":7}]')
const escaped = { 'a"': 0.3333333333333333, 'c\\': ['é', -0] }
rows.push(escaped, escaped)
p(JSON.stringify(rows), JSON.stringify(rows, null, 1))
rows.push({ aa: 8, 4: 9, 2: 10 })
p(JSON.stringify(rows))
bad('[{"ab":1},{"ab" 2}]')
bad('[{"ab":1},{"ab":-}]')
const f = JSON.parse('[-0.0,0.009007199254740992,9007199254740993.5,1.23e-6,1844674407370955161.7]')
p(Object.is(f[0], -0), f)
//@ reviver-26
show(JSON.parse('{"a":[1,{"b":2}],"c":3}', function (k, v) { return typeof v === 'number' ? v * 10 : v }))
//@ reviver-27
show(JSON.parse('[1,2]', (k, v, ctx) => (typeof v === 'number' ? ctx.source : v)))
//@ reviver-28
show(JSON.parse('{"a":1,"b":2}', (k, v) => (k === 'a' ? undefined : v)))
//@ reviver-29
const log = []; JSON.parse('{"x": {"y": [true, null, "s\\"q", -1.50e2]}, "z": {}}', function (k, v, ctx) { log.push([k, typeof v, ctx.source, this === undefined]) ; return v }); show(log)
//@ reviver-30
JSON.parse('{"a":1', () => 1)
//@ reviver-31
JSON.parse('[1]', () => { throw new Error('rev') })
//@ reviver-32
show(JSON.parse('{"a":1,"a":2}', (k, v, ctx) => (k === 'a' ? ctx.source : v)))
//@ reviver-33
show(JSON.parse('[1, 2, 3]', function (k, v, ctx) { if (k === '0') this[1] = 9; return k === '1' ? [v, ctx.source] : v }))
//@ reviver-34
show(JSON.parse('"top"', (k, v, ctx) => [k, v, ctx.source]))
//@ reviver-35
show(JSON.parse(' {"a" : [ ] , "b":{ "c" : 1 } } ', (k, v, ctx) => (k === 'c' ? ctx.source + '!' : v)))
//@ reviver-36
show(JSON.parse('[1,2]', (k, v) => (k === '0' ? undefined : v)))
//@ reviver-37
show(JSON.parse('{"a":{"b":1}}', function (k, v, ctx) { if (k === 'a') return Object.keys(ctx); return v }))
//@ reviver-38
JSON.parse('"a\u0001"')
//@ reviver-39
JSON.parse('[1,')
//@ reviver-40
JSON.parse('  ')
//@ reviver-41
JSON.parse('[\n\n  tru')
//@ reviver-42
JSON.parse('[\r\n1 2]')
//@ reviver-43
JSON.parse('"\u00e9" x')
//@ reviver-44
try { JSON.parse('{') } catch (e) { show(e.stack) }
//@ reviver-45
JSON.parse('\u00e9')
//@ reviver-46
JSON.parse('[1,\r2 3]')
//@ reviver-47
JSON.parse('{"\ud83d\ude00": 1 2}')
//@ json-integer-array
const prefix = '[' + '12,-7,'.repeat(200)
const values = JSON.parse(prefix + '-0,999999999999999]')
text([values.length, values[399], 1 / values[400], values[401]].join(':'))
for (const tail of ['-', '01', '-00', '1,', '1 2']) {
  try { JSON.parse(prefix + tail + ']'); text('accepted') }
  catch (e) { text(e.name) }
}
//= 402:-7:-Infinity:999999999999999
//= SyntaxError
//= SyntaxError
//= SyntaxError
//= SyntaxError
//= SyntaxError
